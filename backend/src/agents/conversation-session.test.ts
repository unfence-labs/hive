import { describe, it, expect, vi, beforeEach, afterEach } from "vitest";
import { EventEmitter } from "node:events";
import { mkdir, rm, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import type { ChildProcess } from "node:child_process";
import type { AgentActivity, WsOutgoing } from "../types.js";

// Mock child_process.spawn before importing the module under test
vi.mock("node:child_process", () => ({
  spawn: vi.fn(),
  execFile: vi.fn((_cmd: string, _args: string[], cb: (err: null, res: { stdout: string; stderr: string }) => void) => cb(null, { stdout: "", stderr: "" })),
}));

import { spawn } from "node:child_process";
import { MAX_AGENT_OUTPUT_CHARS } from "./bounded-output.js";
import { ConversationSession } from "./conversation-session.js";
import * as providerRegistry from "./providers/registry.js";
import { createAgentRunner, type AgentRunnerFactory } from "./runners/factory.js";
import type { AgentRunner, AgentRunnerEvent } from "./runners/types.js";

const mockSpawn = vi.mocked(spawn);
const KIMI_UNRECOGNIZED_MODEL_WARNING =
  '[claude-code:unrecognized_model] {"model":"k3","query_source":"sdk"}';

/** Simple EventEmitter-based mock for stdio streams. */
function createMockStream(): EventEmitter & { push(data: string): void } {
  const emitter = new EventEmitter();
  return Object.assign(emitter, {
    push(data: string) {
      emitter.emit("data", Buffer.from(data));
    },
  });
}

/** Create a fake ChildProcess that we can control. */
function createMockProcess() {
  const proc = new EventEmitter() as ChildProcess & {
    _stdout: ReturnType<typeof createMockStream>;
    _stderr: ReturnType<typeof createMockStream>;
    _stdinEnd: ReturnType<typeof vi.fn>;
    _stdinWrite: ReturnType<typeof vi.fn>;
    kill: ReturnType<typeof vi.fn>;
    pid: number;
    _emitClose: (code: number) => void;
  };
  proc._stdout = createMockStream();
  proc._stderr = createMockStream();
  proc.stdout = proc._stdout as unknown as ChildProcess["stdout"];
  proc.stderr = proc._stderr as unknown as ChildProcess["stderr"];
  proc._stdinEnd = vi.fn();
  proc._stdinWrite = vi.fn();
  proc.stdin = {
    end: proc._stdinEnd,
    write: proc._stdinWrite,
    writable: true,
  } as unknown as ChildProcess["stdin"];
  proc.pid = 12345;
  proc.kill = vi.fn(() => true);
  proc._emitClose = (code: number) => proc.emit("close", code);
  return proc;
}

function assistantLine(text: string, toolUse?: { id: string; name: string; input: unknown }): string {
  const content: unknown[] = [{ type: "text", text }];
  if (toolUse) {
    content.push({ type: "tool_use", ...toolUse });
  }
  return JSON.stringify({ type: "assistant", message: { id: "msg-1", role: "assistant", content } }) + "\n";
}

function assistantToolUseLine(
  toolUse: { id: string; name: string; input: unknown },
  parentToolUseId?: string | null,
): string {
  return JSON.stringify({
    type: "assistant",
    // The Claude CLI stamps sidechain messages with the parent Task/Agent id;
    // omit at top level (the normalizer reads this directly for tool nesting).
    ...(parentToolUseId !== undefined ? { parent_tool_use_id: parentToolUseId } : {}),
    message: {
      id: "msg-1",
      role: "assistant",
      content: [{ type: "tool_use", ...toolUse }],
    },
  }) + "\n";
}

function userLine(toolResults: Array<{ tool_use_id: string; content: string }>): string {
  return JSON.stringify({
    type: "user",
    message: { role: "user", content: toolResults.map((r) => ({ type: "tool_result", ...r })) },
  }) + "\n";
}

function resultLine(sessionId = "sess-123", costUsd = 0.01): string {
  return JSON.stringify({ type: "result", session_id: sessionId, cost_usd: costUsd }) + "\n";
}

async function waitForMessages(
  messages: WsOutgoing[],
  type: WsOutgoing["type"],
  count = 1,
): Promise<WsOutgoing[]> {
  const deadline = Date.now() + 1000;
  while (Date.now() < deadline) {
    const matches = messages.filter((msg) => msg.type === type);
    if (matches.length >= count) return matches;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`Timed out waiting for ${count} "${type}" message(s)`);
}

async function waitForCondition(predicate: () => boolean): Promise<void> {
  const deadline = Date.now() + 1000;
  while (Date.now() < deadline) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error("Timed out waiting for condition");
}

async function waitForStdinMethod(
  proc: ReturnType<typeof createMockProcess>,
  method: string,
  occurrence = 1,
): Promise<{ id: number; method: string; params?: unknown }> {
  const deadline = Date.now() + 1000;
  while (Date.now() < deadline) {
    let seen = 0;
    for (const call of proc._stdinWrite.mock.calls) {
      const raw = String(call[0]).trim();
      if (!raw) continue;
      try {
        const parsed = JSON.parse(raw) as { id?: number; method?: string; params?: unknown };
        if (parsed.method === method && typeof parsed.id === "number") {
          seen++;
          if (seen >= occurrence) {
            return { id: parsed.id, method, params: parsed.params };
          }
        }
      } catch {
        // Ignore partial or non-JSON writes in tests.
      }
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`Timed out waiting for ${method}`);
}

function appServerResponse(id: number, result: unknown): string {
  return JSON.stringify({ id, result }) + "\n";
}

function appServerNotification(method: string, params: unknown): string {
  return JSON.stringify({ method, params }) + "\n";
}

function countStdinMethod(proc: ReturnType<typeof createMockProcess>, method: string): number {
  return proc._stdinWrite.mock.calls.filter((call) => {
    try {
      return (JSON.parse(String(call[0]).trim()) as { method?: string }).method === method;
    } catch {
      return false;
    }
  }).length;
}

function getStdinMethod(
  proc: ReturnType<typeof createMockProcess>,
  method: string,
  occurrence = 1,
): { id: number; method: string; params?: unknown } {
  let seen = 0;
  for (const call of proc._stdinWrite.mock.calls) {
    const raw = String(call[0]).trim();
    if (!raw) continue;
    try {
      const parsed = JSON.parse(raw) as { id?: number; method?: string; params?: unknown };
      if (parsed.method === method && typeof parsed.id === "number") {
        seen++;
        if (seen >= occurrence) {
          return { id: parsed.id, method, params: parsed.params };
        }
      }
    } catch {
      // Ignore partial or non-JSON writes in tests.
    }
  }
  throw new Error(`Missing ${method}`);
}

async function respondToAppServerThreadStart(
  proc: ReturnType<typeof createMockProcess>,
  threadId: string,
): Promise<void> {
  const init = await waitForStdinMethod(proc, "initialize");
  proc._stdout.push(appServerResponse(init.id, {
    userAgent: "codex-test",
    codexHome: "/tmp/codex",
    platformFamily: "unix",
    platformOs: "linux",
  }));

  const threadStart = await waitForStdinMethod(proc, "thread/start");
  proc._stdout.push(appServerResponse(threadStart.id, {
    thread: { id: threadId },
  }));
}

async function completeAppServerTurn(
  proc: ReturnType<typeof createMockProcess>,
  threadId: string,
  turnId: string,
): Promise<{ id: number; method: string; params?: unknown }> {
  await respondToAppServerThreadStart(proc, threadId);
  const turnStart = await waitForStdinMethod(proc, "turn/start");
  proc._stdout.push(appServerResponse(turnStart.id, {
    turn: { id: turnId },
  }));
  proc._stdout.push(appServerNotification("turn/completed", {
    threadId,
    turn: { id: turnId, status: "completed" },
  }));
  return turnStart;
}

function thinkingAssistantLine(thinking: string, text: string): string {
  return JSON.stringify({
    type: "assistant",
    message: {
      id: "msg-1",
      role: "assistant",
      content: [
        { type: "thinking", thinking },
        { type: "text", text },
      ],
    },
  }) + "\n";
}

function reasoningAssistantLine(
  messageId: string,
  content: Array<{ type: "thinking"; thinking: string } | { type: "redacted_thinking"; data: string }>,
): string {
  return JSON.stringify({
    type: "assistant",
    message: { id: messageId, role: "assistant", content },
  }) + "\n";
}

let tempDir: string;

beforeEach(async () => {
  vi.clearAllMocks();
  const os = await import("node:os");
  const fs = await import("node:fs/promises");
  tempDir = await fs.mkdtemp(join(os.tmpdir(), "hive-conv-session-test-"));
});

afterEach(async () => {
  vi.useRealTimers();
  // Let pending fire-and-forget async work (e.g. saveImagesToDisk) settle
  await new Promise((r) => setTimeout(r, 250));
  for (let attempt = 0; attempt < 5; attempt++) {
    try {
      await rm(tempDir, { recursive: true, force: true });
      return;
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code !== "ENOTEMPTY" || attempt === 4) {
        throw err;
      }
      await new Promise((r) => setTimeout(r, 25));
    }
  }
});

describe("ConversationSession", () => {
  let mockProc: ReturnType<typeof createMockProcess>;

  beforeEach(() => {
    mockProc = createMockProcess();
    mockSpawn.mockReturnValue(mockProc);
    providerRegistry.markProviderAvailable("codex", "0.177.3");
  });

  function createSession(opts?: { sessionId?: string; command?: string; skipPermissions?: boolean; sessionKind?: "chat" | "automation" | "brain"; draftPrompt?: string }) {
    return new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: opts?.sessionId,
      command: opts?.command,
      skipPermissions: opts?.skipPermissions,
      sessionKind: opts?.sessionKind,
      draftPrompt: opts?.draftPrompt,
    });
  }

  it.each(["chat", "brain", "automation"] as const)("rejects an outdated harness before persisting a %s message", async (sessionKind) => {
    const session = createSession({ sessionKind, draftPrompt: "Keep this draft" });
    const messages: WsOutgoing[] = [];
    session.on("message", (message) => messages.push(message));
    providerRegistry.recordProviderDetection("codex", true, "0.177.1");

    expect(() => session.sendMessage("Run this", { model: "codex:gpt-5.5" }))
      .toThrow("Update Codex in settings");

    expect(mockSpawn).not.toHaveBeenCalled();
    expect(messages).toEqual([]);
    expect(await session.getMessages()).toEqual([]);
    expect(session.metadata.draftPrompt).toBe("Keep this draft");
    expect(session.metadata.lockedProvider).toBeUndefined();
    expect(session.metadata.lastRunOptions).toBeUndefined();
    expect(session.status).toBe("idle");
  });

  it("blocks goals on an outdated harness and permits retry after an update", async () => {
    const session = createSession();
    providerRegistry.recordProviderDetection("codex", true, null);
    expect(() => session.sendMessage("/goal Ship this", { model: "codex:gpt-5.5" }))
      .toThrow("Update Codex in settings");
    expect(await session.getMessages()).toEqual([]);
    providerRegistry.recordProviderDetection("codex", true, "0.177.3");
    session.sendMessage("Run this", { model: "codex:gpt-5.5" });
    await completeAppServerTurn(mockProc, "updated-thread", "updated-turn");
    await session.drain();
    expect((await session.getMessages()).filter((message) => message.role === "user"))
      .toMatchObject([{ content: "Run this" }]);
  });

  it("rechecks the harness on an existing conversation without changing its selected model", async () => {
    const session = createSession();
    session.sendMessage("First turn", { model: "codex:gpt-5.5" });
    await completeAppServerTurn(mockProc, "existing-thread", "first-turn");
    await session.drain();
    const history = await session.getMessages();
    const runOptions = session.metadata.lastRunOptions;

    providerRegistry.recordProviderDetection("codex", true, "0.177.1");
    expect(() => session.sendMessage("Next turn", { model: "codex:gpt-5.6-sol" }))
      .toThrow("Update Codex in settings");
    expect(session.metadata.lastRunOptions).toEqual(runOptions);
    expect(await session.getMessages()).toEqual(history);
    expect(countStdinMethod(mockProc, "turn/start")).toBe(1);
  });

  it("persists a draft prompt until the first user message", async () => {
    const session = createSession({
      sessionId: "draft-prompt-session",
      draftPrompt: "Fix issue #42",
    });

    await session.persistMetadata();
    expect(session.metadata.draftPrompt).toBe("Fix issue #42");

    session.sendMessage("Fix issue #42");
    expect(session.metadata.draftPrompt).toBeUndefined();

    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);
    await session.drain();

    const persisted = JSON.parse(
      await readFile(join(tempDir, "sessions", "draft-prompt-session", "metadata.json"), "utf-8"),
    );
    expect(persisted.draftPrompt).toBeUndefined();
  });

  async function expectFreshGoalManagementCommandRejected(sessionId: string, command: string): Promise<void> {
    const session = createSession({ sessionId });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage(command, { model: "codex:gpt-5.5" });

    const errors = await waitForMessages(messages, "error");
    expect(errors[0]).toMatchObject({
      sessionId,
      message: "No Codex thread exists yet. Send a message or set a goal objective first.",
    });
    expect(mockSpawn).not.toHaveBeenCalled();
    expect(countStdinMethod(mockProc, "thread/start")).toBe(0);
    expect(countStdinMethod(mockProc, "thread/goal/get")).toBe(0);
    expect(countStdinMethod(mockProc, "thread/goal/clear")).toBe(0);
    expect(countStdinMethod(mockProc, "thread/goal/set")).toBe(0);
    expect(session.metadata.providerSessionId).toBeUndefined();

    const userEvent = messages.find(
      (msg): msg is Extract<WsOutgoing, { type: "user_message" }> => msg.type === "user_message",
    );
    expect(userEvent?.message.goalCommand).toBe(true);
    const userMessage = (await session.getMessages()).find((msg) => msg.role === "user");
    expect(userMessage?.goalCommand).toBe(true);
  }

  async function establishCodexThread(
    session: ConversationSession,
    messages: WsOutgoing[],
    threadId: string,
    turnId: string,
  ): Promise<void> {
    session.sendMessage("Start thread", { model: "codex:gpt-5.5" });
    await completeAppServerTurn(mockProc, threadId, turnId);
    await waitForMessages(messages, "done");
    expect(session.metadata.providerSessionId).toBe(threadId);
  }

  async function resumeCodexGoalThread(threadId: string, occurrence = 1): Promise<void> {
    const threadResume = await waitForStdinMethod(mockProc, "thread/resume", occurrence);
    expect(threadResume.params).toMatchObject({ threadId });
    mockProc._stdout.push(appServerResponse(threadResume.id, { thread: { id: threadId } }));
  }

  async function expectExistingGoalStatusCommand(
    sessionId: string,
    command: string,
    expectedStatus: string,
  ): Promise<void> {
    const session = createSession({ sessionId });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));
    const threadId = `${sessionId}-thread`;

    await establishCodexThread(session, messages, threadId, `${sessionId}-turn`);

    session.sendMessage(command, { model: "codex:gpt-5.5" });

    await resumeCodexGoalThread(threadId);
    const goalSet = await waitForStdinMethod(mockProc, "thread/goal/set");
    expect(goalSet.params).toEqual({
      threadId,
      status: expectedStatus,
    });
    mockProc._stdout.push(appServerResponse(goalSet.id, {
      goal: {
        threadId,
        status: expectedStatus,
      },
    }));

    await waitForMessages(messages, "done", 2);
    expect(countStdinMethod(mockProc, "turn/start")).toBe(1);
  }

  it("survives emit(\"error\") with no external listeners attached", () => {
    const session = createSession({ command: "bash" });
    // Node throws (and would crash the process) on an unhandled "error" event;
    // the constructor's default listener must absorb it.
    expect(() => session.emit("error", new Error("boom"))).not.toThrow();
  });

  it("can orchestrate a turn with an injected fake runner", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("assistant", {
        type: "assistant",
        message: {
          id: "msg-fake",
          role: "assistant",
          content: [{ type: "text", text: "fake reply" }],
        },
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-fake", duration_ms: 9 });
      fakeRunner.emit("exit", 0, "provider-fake");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "claude",
      modelId: "opus-4-7",
      supportsBlockingTools: false,
      providerSessionId: "provider-fake",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "fake-runner-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hello fake");

    const done = await waitForMessages(messages, "done");
    expect(done).toHaveLength(1);
    expect(messages).toContainEqual({
      type: "text_delta",
      sessionId: "fake-runner-session",
      text: "fake reply",
      blockId: "text:msg-fake:0",
    });
    expect(session.metadata.providerSessionId).toBe("provider-fake");
    expect(mockSpawn).not.toHaveBeenCalled();
  });

  it("preserves command metadata when output-only updates stream in", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "command_execution_updated",
        id: "cmd-1",
        command: "npm test",
        cwd: "/tmp/test",
        status: "inProgress",
      });
      fakeRunner.emit("agent_event", {
        type: "command_execution_updated",
        id: "cmd-1",
        outputDelta: "ok\n",
        output: "ok\n",
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-cmd", duration_ms: 4 });
      fakeRunner.emit("exit", 0, "provider-cmd");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-cmd",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "command-metadata-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Run command");

    await waitForMessages(messages, "done");
    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const commandInput = JSON.parse(assistant?.toolCalls?.[0]?.input ?? "{}") as { command?: string; cwd?: string };

    expect(commandInput).toMatchObject({
      command: "npm test",
      cwd: "/tmp/test",
    });
    expect(assistant?.toolCalls?.[0]?.output).toBe("ok\n");
    expect(assistant?.timeline).toEqual([{ type: "activity", id: "cmd-1" }]);
  });

  it("classifies Codex command action reads as Read compatibility tools", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "command_execution_updated",
        id: "cmd-read",
        command: "cat README.md",
        cwd: "/tmp/test",
        status: "inProgress",
        commandActions: [{
          type: "read",
          command: "cat README.md",
          name: "cat",
          path: "/tmp/test/README.md",
        }],
      });
      fakeRunner.emit("agent_event", {
        type: "command_execution_updated",
        id: "cmd-read",
        output: "# Demo\n",
        status: "completed",
        exitCode: 0,
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-read", duration_ms: 4 });
      fakeRunner.emit("exit", 0, "provider-read");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-read",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "command-read-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Read file");

    await waitForMessages(messages, "done");
    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const tool = assistant?.toolCalls?.[0];
    const input = JSON.parse(tool?.input ?? "{}") as { file_path?: string; command?: string };

    expect(tool?.name).toBe("Read");
    expect(tool?.output).toBe("# Demo\n");
    expect(input).toMatchObject({
      file_path: "/tmp/test/README.md",
      command: "cat README.md",
    });
    expect(assistant?.agentActivities?.[0]).toMatchObject({
      id: "cmd-read",
      kind: "command_execution",
      commandActions: [{
        type: "read",
        command: "cat README.md",
        name: "cat",
        path: "/tmp/test/README.md",
      }],
    });
  });

  it("streams and persists command activities while keeping tool compatibility events", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "command_execution_updated",
        id: "cmd-rich",
        command: "npm test",
        cwd: "/tmp/test",
        status: "inProgress",
      });
      fakeRunner.emit("agent_event", {
        type: "command_execution_updated",
        id: "cmd-rich",
        outputDelta: "pass\n",
      });
      fakeRunner.emit("agent_event", {
        type: "command_execution_updated",
        id: "cmd-rich",
        status: "completed",
        exitCode: 0,
        durationMs: 123,
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-rich", duration_ms: 123 });
      fakeRunner.emit("exit", 0, "provider-rich");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-rich",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "command-activity-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Run command");

    await waitForMessages(messages, "done");

    const activities = messages.filter((msg) => msg.type === "agent_activity");
    expect(activities).toHaveLength(3);
    expect(activities.at(-1)).toEqual({
      type: "agent_activity",
      sessionId: "command-activity-session",
      activity: {
        id: "cmd-rich",
        kind: "command_execution",
        command: "npm test",
        cwd: "/tmp/test",
        status: "completed",
        output: "pass\n",
        exitCode: 0,
        durationMs: 123,
      },
    });
    expect(messages.some((msg) => msg.type === "tool_use" && msg.id === "cmd-rich")).toBe(true);
    expect(messages.some((msg) => msg.type === "tool_result" && msg.toolUseId === "cmd-rich")).toBe(true);

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    expect(assistant?.agentActivities).toEqual([
      {
        id: "cmd-rich",
        kind: "command_execution",
        command: "npm test",
        cwd: "/tmp/test",
        status: "completed",
        output: "pass\n",
        exitCode: 0,
        durationMs: 123,
      },
    ]);
  });

  it("streams and persists sub-agent activity updates by item id", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "subagent_activity_updated",
        id: "subagent-activity",
        activityKind: "started",
        agentThreadId: "thread-child",
        agentPath: "/root/worker",
      });
      fakeRunner.emit("agent_event", {
        type: "subagent_activity_updated",
        id: "subagent-activity",
        activityKind: "interrupted",
        agentThreadId: "thread-child",
        agentPath: "/root/worker",
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-subagent-activity", duration_ms: 1 });
      fakeRunner.emit("exit", 0, "provider-subagent-activity");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-subagent-activity",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "subagent-activity-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Inspect with a sub-agent");

    await waitForMessages(messages, "done");

    expect(messages.filter((msg) => msg.type === "agent_activity")).toEqual([
      {
        type: "agent_activity",
        sessionId: "subagent-activity-session",
        activity: {
          id: "subagent-activity",
          kind: "subagent_activity",
          activityKind: "started",
          agentThreadId: "thread-child",
          agentPath: "/root/worker",
        },
      },
      {
        type: "agent_activity",
        sessionId: "subagent-activity-session",
        activity: {
          id: "subagent-activity",
          kind: "subagent_activity",
          activityKind: "interrupted",
          agentThreadId: "thread-child",
          agentPath: "/root/worker",
        },
      },
    ]);

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    expect(assistant?.agentActivities).toEqual([{
      id: "subagent-activity",
      kind: "subagent_activity",
      activityKind: "interrupted",
      agentThreadId: "thread-child",
      agentPath: "/root/worker",
    }]);
  });

  it("streams and persists context compaction updates by item id", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "context_compaction_updated",
        id: "compaction-1",
        status: "inProgress",
      });
      fakeRunner.emit("agent_event", {
        type: "context_compaction_updated",
        id: "compaction-1",
        status: "completed",
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-compaction", duration_ms: 1 });
      fakeRunner.emit("exit", 0, "provider-compaction");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-compaction",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "compaction-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Keep working past the context limit");

    await waitForMessages(messages, "done");

    expect(messages.filter((msg) => msg.type === "agent_activity")).toEqual([
      {
        type: "agent_activity",
        sessionId: "compaction-session",
        activity: { id: "compaction-1", kind: "context_compaction", status: "inProgress" },
      },
      {
        type: "agent_activity",
        sessionId: "compaction-session",
        activity: { id: "compaction-1", kind: "context_compaction", status: "completed" },
      },
    ]);

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    expect(assistant?.agentActivities).toEqual([{
      id: "compaction-1",
      kind: "context_compaction",
      status: "completed",
    }]);
  });

  it("bounds large command outputs before streaming and persistence", async () => {
    const largeOutput = "x".repeat(MAX_AGENT_OUTPUT_CHARS + 2048);
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "command_execution_updated",
        id: "cmd-large",
        command: "cat huge.log",
        cwd: "/tmp/test",
        status: "completed",
        output: largeOutput,
        exitCode: 0,
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-large", duration_ms: 12 });
      fakeRunner.emit("exit", 0, "provider-large");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-large",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "large-command-output-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Read huge log");

    await waitForMessages(messages, "done");
    const toolResult = messages.find((msg) => msg.type === "tool_result");
    const activity = messages.find((msg) => msg.type === "agent_activity");
    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const persistedOutput = assistant?.toolCalls?.[0]?.output;
    const persistedActivity = assistant?.agentActivities?.[0];

    expect(toolResult?.type === "tool_result" ? toolResult.output : "").toContain("Output truncated by Hive");
    expect(toolResult?.type === "tool_result" ? toolResult.output.length : 0).toBeLessThanOrEqual(MAX_AGENT_OUTPUT_CHARS);
    expect(activity?.type === "agent_activity" && activity.activity.kind === "command_execution"
      ? activity.activity.output
      : "").toContain("Output truncated by Hive");
    expect(persistedOutput).toContain("Output truncated by Hive");
    expect(persistedOutput?.length).toBeLessThanOrEqual(MAX_AGENT_OUTPUT_CHARS);
    expect(persistedActivity?.kind === "command_execution" ? persistedActivity.output : "").toContain("Output truncated by Hive");
  });

  it("preserves multi-file change activity details and persists them across reload", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "file_change_updated",
        id: "files-rich",
        status: "completed",
        files: [
          { path: "src/a.ts", diff: "--- a/src/a.ts\n+++ b/src/a.ts\n+one", kind: "update", status: "completed" },
          { path: "src/b.ts", diff: "--- a/src/b.ts\n+++ b/src/b.ts\n-two", kind: "delete", status: "completed" },
        ],
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-files" });
      fakeRunner.emit("exit", 0, "provider-files");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-files",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "file-activity-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Edit files");

    await waitForMessages(messages, "done");
    const activityEvent = messages.find((msg) => msg.type === "agent_activity");
    expect(activityEvent).toEqual({
      type: "agent_activity",
      sessionId: "file-activity-session",
      activity: {
        id: "files-rich",
        kind: "file_change",
        status: "completed",
        files: [
          { path: "src/a.ts", diff: "--- a/src/a.ts\n+++ b/src/a.ts\n+one", kind: "update", status: "completed" },
          { path: "src/b.ts", diff: "--- a/src/b.ts\n+++ b/src/b.ts\n-two", kind: "delete", status: "completed" },
        ],
      },
    });

    const loaded = await ConversationSession.load({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "file-activity-session",
    });
    const assistant = (await loaded.getMessages()).find((msg) => msg.role === "assistant");
    expect(assistant?.agentActivities?.[0]).toMatchObject({
      id: "files-rich",
      kind: "file_change",
      files: [
        { path: "src/a.ts", kind: "update" },
        { path: "src/b.ts", kind: "delete" },
      ],
    });
    const toolInput = JSON.parse(assistant?.toolCalls?.[0]?.input ?? "{}") as { files?: unknown[] };
    expect(toolInput.files).toHaveLength(2);
  });

  it("builds raw-file preview URLs for image activities and merges generation updates", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "image_view_updated",
        id: "image-1",
        path: "/tmp/test/assets/screenshot.png",
        relativePath: "assets/screenshot.png",
      });
      fakeRunner.emit("agent_event", {
        type: "image_generation_updated",
        id: "gen-1",
        status: "inProgress",
        revisedPrompt: "A hive logo",
      });
      fakeRunner.emit("agent_event", {
        type: "image_generation_updated",
        id: "gen-1",
        status: "completed",
        savedPath: "/tmp/test/generated/logo.png",
        relativePath: "generated/logo.png",
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-image" });
      fakeRunner.emit("exit", 0, "provider-image");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-image",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "image-activity-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Show images");

    await waitForMessages(messages, "done");
    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    expect(assistant?.agentActivities).toEqual([
      {
        id: "image-1",
        kind: "image_view",
        path: "/tmp/test/assets/screenshot.png",
        relativePath: "assets/screenshot.png",
        imageUrl: "/api/workspaces/ws-test/file/raw?path=assets%2Fscreenshot.png",
        outsideWorkspace: undefined,
      },
      {
        id: "gen-1",
        kind: "image_generation",
        status: "completed",
        revisedPrompt: "A hive logo",
        result: undefined,
        savedPath: "/tmp/test/generated/logo.png",
        relativePath: "generated/logo.png",
        imageUrl: "/api/workspaces/ws-test/file/raw?path=generated%2Flogo.png",
      },
    ]);
  });

  it("copies an out-of-workspace generated image into session attachments for preview", async () => {
    const os = await import("node:os");
    const fs = await import("node:fs/promises");
    const generatedDir = await fs.mkdtemp(join(os.tmpdir(), "hive-codex-gen-"));
    const generatedPath = join(generatedDir, "ig_logo.png");
    await fs.writeFile(generatedPath, Buffer.from("fake-png-bytes"));

    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "image_generation_updated",
        id: "gen-1",
        status: "completed",
        revisedPrompt: "A hive logo",
        savedPath: generatedPath,
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-gen" });
      fakeRunner.emit("exit", 0, "provider-gen");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-gen",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "image-gen-copy-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Generate a logo");

    await waitForMessages(messages, "done");

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const activity = assistant?.agentActivities?.[0];
    expect(activity).toMatchObject({
      id: "gen-1",
      kind: "image_generation",
      savedPath: generatedPath,
    });
    const generation = activity as Extract<typeof activity, { kind: "image_generation" }> & { imageUrl?: string };
    expect(generation.imageUrl).toMatch(
      /^\/api\/workspaces\/ws-test\/sessions\/image-gen-copy-session\/attachments\/gen-[\w-]+\.png$/,
    );
    const filename = generation.imageUrl!.split("/").pop()!;
    const copied = await readFile(
      join(tempDir, "sessions", "image-gen-copy-session", "attachments", filename),
    );
    expect(copied.toString()).toBe("fake-png-bytes");

    await rm(generatedDir, { recursive: true, force: true });
  });

  it("copies an out-of-workspace image view into session attachments for preview", async () => {
    const os = await import("node:os");
    const fs = await import("node:fs/promises");
    const screenshotDir = await fs.mkdtemp(join(os.tmpdir(), "hive-codex-view-"));
    const screenshotPath = join(screenshotDir, "rouen-light.png");
    await fs.writeFile(screenshotPath, Buffer.from("fake-screenshot-bytes"));

    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "image_view_updated",
        id: "image-1",
        path: screenshotPath,
        outsideWorkspace: true,
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-view" });
      fakeRunner.emit("exit", 0, "provider-view");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-view",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "image-view-copy-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Show screenshot");

    await waitForMessages(messages, "done");

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const activity = assistant?.agentActivities?.[0];
    expect(activity).toMatchObject({
      id: "image-1",
      kind: "image_view",
      path: screenshotPath,
    });
    const imageView = activity as Extract<typeof activity, { kind: "image_view" }> & { imageUrl?: string };
    expect(imageView.outsideWorkspace).toBeUndefined();
    expect(imageView.imageUrl).toMatch(
      /^\/api\/workspaces\/ws-test\/sessions\/image-view-copy-session\/attachments\/view-[\w-]+\.png$/,
    );
    const filename = imageView.imageUrl!.split("/").pop()!;
    const copied = await readFile(
      join(tempDir, "sessions", "image-view-copy-session", "attachments", filename),
    );
    expect(copied.toString()).toBe("fake-screenshot-bytes");

    await rm(screenshotDir, { recursive: true, force: true });
  });

  it("keeps a copied out-of-workspace image view preview when the same item re-emits", async () => {
    const os = await import("node:os");
    const fs = await import("node:fs/promises");
    const screenshotDir = await fs.mkdtemp(join(os.tmpdir(), "hive-codex-view-reemit-"));
    const screenshotPath = join(screenshotDir, "rouen-dark.png");
    await fs.writeFile(screenshotPath, Buffer.from("fake-screenshot-bytes"));

    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    const messages: WsOutgoing[] = [];
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "image_view_updated",
        id: "image-1",
        path: screenshotPath,
        outsideWorkspace: true,
      });
      void waitForCondition(() =>
        messages.some((msg) =>
          msg.type === "agent_activity" &&
          msg.activity.kind === "image_view" &&
          Boolean(msg.activity.imageUrl),
        ),
      ).then(() => {
        fakeRunner.emit("agent_event", {
          type: "image_view_updated",
          id: "image-1",
          path: screenshotPath,
          outsideWorkspace: true,
        });
        fakeRunner.emit("result", { type: "result", session_id: "provider-view-reemit" });
        fakeRunner.emit("exit", 0, "provider-view-reemit");
      }).catch((err: unknown) => fakeRunner.emit("error", err instanceof Error ? err : new Error(String(err))));
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-view-reemit",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "image-view-reemit-session",
      runnerFactory,
    });
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Show screenshot");

    await waitForMessages(messages, "done");

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const imageView = assistant?.agentActivities?.[0] as
      | (Extract<AgentActivity, { kind: "image_view" }> & { imageUrl?: string })
      | undefined;
    expect(imageView?.outsideWorkspace).toBeUndefined();
    expect(imageView?.imageUrl).toMatch(
      /^\/api\/workspaces\/ws-test\/sessions\/image-view-reemit-session\/attachments\/view-[\w-]+\.png$/,
    );

    await rm(screenshotDir, { recursive: true, force: true });
  });

  it("retries an out-of-workspace image view copy when the file appears on re-emit", async () => {
    const os = await import("node:os");
    const fs = await import("node:fs/promises");
    const screenshotDir = await fs.mkdtemp(join(os.tmpdir(), "hive-codex-view-retry-"));
    const screenshotPath = join(screenshotDir, "rouen-settings-dark.png");

    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "image_view_updated",
        id: "image-1",
        path: screenshotPath,
        outsideWorkspace: true,
      });
      void (async () => {
        await new Promise((resolve) => setTimeout(resolve, 25));
        await fs.writeFile(screenshotPath, Buffer.from("late-screenshot-bytes"));
        fakeRunner.emit("agent_event", {
          type: "image_view_updated",
          id: "image-1",
          path: screenshotPath,
          outsideWorkspace: true,
        });
        fakeRunner.emit("result", { type: "result", session_id: "provider-view-retry" });
        fakeRunner.emit("exit", 0, "provider-view-retry");
      })().catch((err: unknown) => fakeRunner.emit("error", err instanceof Error ? err : new Error(String(err))));
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-view-retry",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "image-view-retry-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Show screenshot");

    await waitForMessages(messages, "done");

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const imageView = assistant?.agentActivities?.[0] as
      | (Extract<AgentActivity, { kind: "image_view" }> & { imageUrl?: string })
      | undefined;
    expect(imageView?.outsideWorkspace).toBeUndefined();
    expect(imageView?.imageUrl).toMatch(
      /^\/api\/workspaces\/ws-test\/sessions\/image-view-retry-session\/attachments\/view-[\w-]+\.png$/,
    );
    const filename = imageView!.imageUrl!.split("/").pop()!;
    const copied = await readFile(
      join(tempDir, "sessions", "image-view-retry-session", "attachments", filename),
    );
    expect(copied.toString()).toBe("late-screenshot-bytes");

    await rm(screenshotDir, { recursive: true, force: true });
  });

  it("copies an extensionless out-of-workspace image view using the detected image type", async () => {
    const os = await import("node:os");
    const fs = await import("node:fs/promises");
    const screenshotDir = await fs.mkdtemp(join(os.tmpdir(), "hive-codex-view-extensionless-"));
    const screenshotPath = join(screenshotDir, "rouen-cache-image");
    const pngBytes = Buffer.concat([
      Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
      Buffer.from("fake-extensionless-png"),
    ]);
    await fs.writeFile(screenshotPath, pngBytes);

    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "image_view_updated",
        id: "image-1",
        path: screenshotPath,
        outsideWorkspace: true,
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-view-extensionless" });
      fakeRunner.emit("exit", 0, "provider-view-extensionless");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-view-extensionless",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "image-view-extensionless-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Show screenshot");

    await waitForMessages(messages, "done");

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const imageView = assistant?.agentActivities?.[0] as
      | (Extract<AgentActivity, { kind: "image_view" }> & { imageUrl?: string })
      | undefined;
    expect(imageView?.imageUrl).toMatch(
      /^\/api\/workspaces\/ws-test\/sessions\/image-view-extensionless-session\/attachments\/view-[\w-]+\.png$/,
    );
    const filename = imageView!.imageUrl!.split("/").pop()!;
    const copied = await readFile(
      join(tempDir, "sessions", "image-view-extensionless-session", "attachments", filename),
    );
    expect(copied.equals(pngBytes)).toBe(true);

    await rm(screenshotDir, { recursive: true, force: true });
  });

  it("does not copy an out-of-workspace non-image view into session attachments", async () => {
    const os = await import("node:os");
    const fs = await import("node:fs/promises");
    const tempDataDir = await fs.mkdtemp(join(os.tmpdir(), "hive-codex-view-text-"));
    const textPath = join(tempDataDir, "notes.txt");
    await fs.writeFile(textPath, "not an image");

    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "image_view_updated",
        id: "image-1",
        path: textPath,
        outsideWorkspace: true,
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-view-text" });
      fakeRunner.emit("exit", 0, "provider-view-text");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-view-text",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "image-view-non-image-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Show text as image");

    await waitForMessages(messages, "done");

    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    const imageView = assistant?.agentActivities?.[0] as
      | (Extract<AgentActivity, { kind: "image_view" }> & { imageUrl?: string })
      | undefined;
    expect(imageView).toMatchObject({
      id: "image-1",
      kind: "image_view",
      path: textPath,
      outsideWorkspace: true,
    });
    expect(imageView?.imageUrl).toBeUndefined();

    await rm(tempDataDir, { recursive: true, force: true });
  });

  it("streams and persists plan update activities", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "plan_updated",
        id: "plan-rich",
        steps: [
          { text: "Inspect", status: "completed" },
          { text: "Implement", status: "inProgress" },
        ],
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-plan" });
      fakeRunner.emit("exit", 0, "provider-plan");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-plan",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "plan-activity-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Plan");

    await waitForMessages(messages, "done");
    expect(messages).toContainEqual({
      type: "agent_activity",
      sessionId: "plan-activity-session",
      activity: {
        id: "plan-rich",
        kind: "plan_update",
        steps: [
          { text: "Inspect", status: "completed" },
          { text: "Implement", status: "inProgress" },
        ],
      },
    });
    const assistant = (await session.getMessages()).find((msg) => msg.role === "assistant");
    expect(assistant?.agentActivities?.[0]).toMatchObject({ id: "plan-rich", kind: "plan_update" });
    expect(assistant?.toolCalls).toBeUndefined();
  });

  it("streams and persists goal update activities", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "goal_updated",
        id: "codex-goal-thread-1",
        active: true,
        threadId: "thread-1",
        objective: "Implement the backend protocol foundation",
        status: "active",
        tokenBudget: 10000,
        tokensUsed: 1234,
        timeUsedSeconds: 45,
        createdAt: 1_779_300_000,
        updatedAt: 1_779_300_060,
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-goal" });
      fakeRunner.emit("exit", 0, "provider-goal");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-goal",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "goal-activity-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Set a goal", { model: "codex:gpt-5.5" });

    await waitForMessages(messages, "done");
    expect(messages).toContainEqual({
      type: "agent_activity",
      sessionId: "goal-activity-session",
      activity: {
        id: "codex-goal-thread-1",
        kind: "goal_update",
        active: true,
        threadId: "thread-1",
        objective: "Implement the backend protocol foundation",
        status: "active",
        tokenBudget: 10000,
        tokensUsed: 1234,
        timeUsedSeconds: 45,
        createdAt: 1_779_300_000,
        updatedAt: 1_779_300_060,
      },
    });
    const assistant = (await session.getMessages()).find((msg) => msg.role === "assistant");
    expect(assistant?.agentActivities?.[0]).toMatchObject({
      id: "codex-goal-thread-1",
      kind: "goal_update",
      active: true,
    });
    expect(assistant?.toolCalls).toBeUndefined();
  });

  it("persists cleared goal activity as inactive state", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("agent_event", {
        type: "goal_updated",
        id: "codex-goal-thread-1",
        active: true,
        threadId: "thread-1",
        objective: "Implement the backend protocol foundation",
      });
      fakeRunner.emit("agent_event", {
        type: "goal_updated",
        id: "codex-goal-thread-1",
        active: false,
        threadId: "thread-1",
      });
      fakeRunner.emit("result", { type: "result", session_id: "provider-goal-clear" });
      fakeRunner.emit("exit", 0, "provider-goal-clear");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "codex",
      modelId: "gpt-5.5",
      supportsBlockingTools: false,
      providerSessionId: "provider-goal-clear",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "goal-clear-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Clear goal", { model: "codex:gpt-5.5" });

    await waitForMessages(messages, "done");
    const persisted = await session.getMessages();
    const assistant = persisted.find((msg) => msg.role === "assistant");
    expect(assistant?.agentActivities).toEqual([
      {
        id: "codex-goal-thread-1",
        kind: "goal_update",
        active: false,
        threadId: "thread-1",
      },
    ]);
  });

  it("routes Codex /goal objectives through thread/goal/set without starting a turn", async () => {
    const session = createSession({ sessionId: "goal-command-session" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("  /goal Ship backend support", {
      model: "codex:gpt-5.5",
      outputStyle: "friendly",
    });

    await respondToAppServerThreadStart(mockProc, "thread-goal-1");
    expect(getStdinMethod(mockProc, "thread/start").params).toMatchObject({ personality: "friendly" });

    const goalSet = await waitForStdinMethod(mockProc, "thread/goal/set");
    expect(goalSet.params).toEqual({
      threadId: "thread-goal-1",
      objective: "Ship backend support",
      status: "active",
    });
    mockProc._stdout.push(appServerResponse(goalSet.id, {
      goal: {
        threadId: "thread-goal-1",
        objective: "Ship backend support",
        status: "active",
      },
    }));

    await waitForMessages(messages, "done");
    expect(countStdinMethod(mockProc, "turn/start")).toBe(0);

    const userEvent = messages.find(
      (msg): msg is Extract<WsOutgoing, { type: "user_message" }> => msg.type === "user_message",
    );
    expect(userEvent?.message.goalCommand).toBe(true);
    const userMessage = (await session.getMessages()).find((msg) => msg.role === "user");
    expect(userMessage?.goalCommand).toBe(true);
    expect(session.metadata.providerSessionId).toBe("thread-goal-1");
  });

  it("rejects overlong Codex /goal objectives before creating a thread", async () => {
    const session = createSession({ sessionId: "goal-command-overlong-session" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage(`/goal ${"a".repeat(4001)}`, { model: "codex:gpt-5.5" });

    const errors = await waitForMessages(messages, "error");
    expect(errors).toEqual([
      {
        type: "error",
        sessionId: "goal-command-overlong-session",
        message: "Codex goal objective must be 4,000 characters or fewer.",
      },
    ]);
    expect(countStdinMethod(mockProc, "thread/start")).toBe(0);
    expect(countStdinMethod(mockProc, "thread/resume")).toBe(0);
    expect(countStdinMethod(mockProc, "thread/goal/set")).toBe(0);
    expect(session.metadata.providerSessionId).toBeUndefined();
    const userMessage = (await session.getMessages()).find((msg) => msg.role === "user");
    expect(userMessage?.goalCommand).toBe(true);
  });

  it("emits a single terminal event when stopped during a pending /goal request", async () => {
    const session = createSession({ sessionId: "goal-stop-command-session" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("/goal Ship backend support", { model: "codex:gpt-5.5" });

    await respondToAppServerThreadStart(mockProc, "thread-goal-stop");
    // Wait until the goal request is in flight, then stop before it resolves.
    await waitForStdinMethod(mockProc, "thread/goal/set");

    session.stop();

    const cancelled = await waitForMessages(messages, "cancelled");
    // Let the rejected goal-request promise's .catch run: without the no-turn
    // finalize guard it would finalize a second time and emit a ghost error.
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(cancelled).toHaveLength(1);
    expect(messages.filter((msg) => msg.type === "error")).toHaveLength(0);
    expect(messages.filter((msg) => msg.type === "done")).toHaveLength(0);
  });

  it("refuses fresh Codex /goal without creating a provider thread", async () => {
    await expectFreshGoalManagementCommandRejected("goal-fresh-get-command-session", "/goal");
  });

  it("refuses fresh Codex /goal clear without creating a provider thread", async () => {
    await expectFreshGoalManagementCommandRejected("goal-fresh-clear-command-session", "/goal clear");
  });

  it("refuses fresh Codex /goal complete without treating complete as an objective", async () => {
    await expectFreshGoalManagementCommandRejected("goal-fresh-complete-command-session", "/goal complete");
  });

  it("routes existing Codex /goal clear through thread/goal/clear without starting a turn", async () => {
    const session = createSession({ sessionId: "goal-clear-command-session" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    await establishCodexThread(session, messages, "thread-goal-clear", "turn-goal-clear");

    session.sendMessage("/goal clear", { model: "codex:gpt-5.5" });

    await resumeCodexGoalThread("thread-goal-clear");
    const goalClear = await waitForStdinMethod(mockProc, "thread/goal/clear");
    expect(goalClear.params).toEqual({ threadId: "thread-goal-clear" });
    mockProc._stdout.push(appServerResponse(goalClear.id, {}));

    await waitForMessages(messages, "done", 2);
    expect(countStdinMethod(mockProc, "turn/start")).toBe(1);
    const userMessage = (await session.getMessages()).find((msg) => msg.role === "user" && msg.content === "/goal clear");
    expect(userMessage?.goalCommand).toBe(true);
  });

  it("routes existing Codex /goal pause through thread/goal/set with paused status", async () => {
    await expectExistingGoalStatusCommand("goal-pause-command-session", "/goal pause", "paused");
  });

  it("routes existing Codex /goal resume through thread/goal/set with active status", async () => {
    await expectExistingGoalStatusCommand("goal-resume-command-session", "/goal resume", "active");
  });

  it("routes existing Codex /goal complete through thread/goal/set with complete status", async () => {
    await expectExistingGoalStatusCommand("goal-complete-command-session", "/goal complete", "complete");
  });

  it("routes existing Codex /goal blocked through thread/goal/set with blocked status", async () => {
    await expectExistingGoalStatusCommand("goal-blocked-command-session", "/goal blocked", "blocked");
  });

  it("routes existing Codex /goal usage-limited through thread/goal/set with usageLimited status", async () => {
    await expectExistingGoalStatusCommand("goal-usage-limited-command-session", "/goal usage-limited", "usageLimited");
  });

  it("routes existing Codex /goal budget-limited through thread/goal/set with budgetLimited status", async () => {
    await expectExistingGoalStatusCommand("goal-budget-limited-command-session", "/goal budget-limited", "budgetLimited");
  });

  it("routes existing bare Codex /goal through thread/goal/get without starting a turn", async () => {
    const session = createSession({ sessionId: "goal-get-command-session" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    await establishCodexThread(session, messages, "thread-goal-get", "turn-goal-get");

    session.sendMessage("/goal", { model: "codex:gpt-5.5" });

    await resumeCodexGoalThread("thread-goal-get");
    const goalGet = await waitForStdinMethod(mockProc, "thread/goal/get");
    expect(goalGet.params).toEqual({ threadId: "thread-goal-get" });
    mockProc._stdout.push(appServerResponse(goalGet.id, {
      goal: {
        threadId: "thread-goal-get",
        objective: "Ship backend support",
        status: "active",
      },
    }));

    await waitForMessages(messages, "done", 2);
    expect(countStdinMethod(mockProc, "turn/start")).toBe(1);
    const userMessage = (await session.getMessages()).find((msg) => msg.role === "user" && msg.content === "/goal");
    expect(userMessage?.goalCommand).toBe(true);
  });

  it("does not mark non-Codex /goal user messages", async () => {
    const fakeRunner = new EventEmitter<AgentRunnerEvent>() as EventEmitter<AgentRunnerEvent> & AgentRunner;
    fakeRunner.start = vi.fn(() => {
      fakeRunner.emit("result", { type: "result", session_id: "provider-claude-goal" });
      fakeRunner.emit("exit", 0, "provider-claude-goal");
    });
    fakeRunner.stop = vi.fn(() => {});

    const runnerFactory: AgentRunnerFactory = vi.fn(() => ({
      runner: fakeRunner,
      protocol: "process" as const,
      providerId: "claude",
      modelId: "opus-4-7",
      supportsBlockingTools: false,
      providerSessionId: "provider-claude-goal",
      debug: { command: "fake", args: [] },
      start: fakeRunner.start,
    }));
    const session = new ConversationSession({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "non-codex-goal-command-session",
      runnerFactory,
    });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("/goal This is just text", { model: "claude:opus-4-7" });

    await waitForMessages(messages, "done");
    const userEvent = messages.find((msg): msg is Extract<WsOutgoing, { type: "user_message" }> => msg.type === "user_message");
    expect(userEvent?.message.goalCommand).toBeUndefined();
    const userMessage = (await session.getMessages()).find((msg) => msg.role === "user");
    expect(userMessage?.goalCommand).toBeUndefined();
  });

  it("keeps /goalkeeper as a normal Codex turn", async () => {
    const session = createSession({ sessionId: "goal-prefix-session" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("/goalkeeper is not a command", { model: "codex:gpt-5.5" });

    const turnStart = await completeAppServerTurn(mockProc, "thread-goal-prefix", "turn-goal-prefix");
    expect(turnStart.params).toMatchObject({
      threadId: "thread-goal-prefix",
      input: [{ type: "text", text: "/goalkeeper is not a command", text_elements: [] }],
    });
    await waitForMessages(messages, "done");
    expect(countStdinMethod(mockProc, "thread/goal/set")).toBe(0);
    expect(countStdinMethod(mockProc, "thread/goal/clear")).toBe(0);
    const userMessage = (await session.getMessages()).find((msg) => msg.role === "user");
    expect(userMessage?.goalCommand).toBeUndefined();
  });

  it("keeps /goal in the middle of a message as a normal Codex turn", async () => {
    const session = createSession({ sessionId: "goal-middle-session" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Please check why /goal clear does not work", { model: "codex:gpt-5.5" });

    const turnStart = await completeAppServerTurn(mockProc, "thread-goal-middle", "turn-goal-middle");
    expect(turnStart.params).toMatchObject({
      threadId: "thread-goal-middle",
      input: [{ type: "text", text: "Please check why /goal clear does not work", text_elements: [] }],
    });
    await waitForMessages(messages, "done");
    expect(countStdinMethod(mockProc, "thread/goal/set")).toBe(0);
    expect(countStdinMethod(mockProc, "thread/goal/clear")).toBe(0);
    const userMessage = (await session.getMessages()).find((msg) => msg.role === "user");
    expect(userMessage?.goalCommand).toBeUndefined();
  });

  it("creates session with a sessionId", () => {
    const session = createSession();
    expect(session.sessionId).toBeTruthy();
    expect(typeof session.sessionId).toBe("string");
    expect(session.status).toBe("idle");
  });

  it("uses provided sessionId", () => {
    const session = createSession({ sessionId: "my-session" });
    expect(session.sessionId).toBe("my-session");
  });

  it("spawns correct CLI command for first message (--session-id)", () => {
    const session = createSession({ sessionId: "sess-1", command: "claude" });

    session.sendMessage("Hello");

    expect(mockSpawn).toHaveBeenCalledTimes(1);
    const args = mockSpawn.mock.calls[0][1] as string[];
    expect(args).toContain("--print");
    expect(args).toContain("--verbose");
    expect(args).toContain("--dangerously-skip-permissions");
    expect(args).toContain("--session-id");
    expect(args).not.toContain("--resume");
    expect(args.slice(-2)).toEqual(["-p", "Hello"]);
    expect(mockProc._stdinEnd).toHaveBeenCalledTimes(1);
  });

  it("omits --dangerously-skip-permissions when disabled", () => {
    const session = createSession({ sessionId: "sess-no-skip", command: "claude", skipPermissions: false });

    session.sendMessage("Hello");

    const args = mockSpawn.mock.calls[0]?.[1] as string[];
    expect(args).not.toContain("--dangerously-skip-permissions");
  });

  it("uses --permission-mode plan when plan mode is enabled", () => {
    const session = createSession({ sessionId: "sess-plan-mode", command: "claude", skipPermissions: true });

    session.sendMessage("Plan this", { planMode: true });

    const args = mockSpawn.mock.calls[0]?.[1] as string[];
    expect(args).toContain("--permission-mode");
    expect(args).toContain("plan");
    expect(args).not.toContain("--dangerously-skip-permissions");
  });

  it("passes --effort with thinking level when provided", () => {
    const session = createSession({ sessionId: "sess-effort-low", command: "claude" });

    session.sendMessage("Hello", { thinkingLevel: "low" });

    const args = mockSpawn.mock.calls[0]?.[1] as string[];
    const idx = args.indexOf("--effort");
    expect(idx).toBeGreaterThanOrEqual(0);
    expect(args[idx + 1]).toBe("low");
  });

  it("omits --effort when thinkingLevel is not provided", () => {
    const session = createSession({ sessionId: "sess-effort-default", command: "claude" });

    session.sendMessage("Hello");

    const args = mockSpawn.mock.calls[0]?.[1] as string[];
    expect(args).not.toContain("--effort");
  });

  it("routes K3.1 Pro model and effort through every Claude harness path", () => {
    const session = createSession({ sessionId: "sess-kimi-k3" });

    session.sendMessage("Hello", { model: "kimi:k3.1-pro-1m", thinkingLevel: "low" });

    const [command, args, spawnOptions] = mockSpawn.mock.calls[0] as [
      string,
      string[],
      { env?: Record<string, string> },
    ];
    expect(command).toBe("claude");
    expect(args).toEqual(expect.arrayContaining(["--model", "k3.1-pro[1m]", "--effort", "low"]));
    expect(spawnOptions.env).toMatchObject({
      ANTHROPIC_MODEL: "k3.1-pro[1m]",
      ANTHROPIC_DEFAULT_HAIKU_MODEL: "k3.1-pro[1m]",
      ANTHROPIC_DEFAULT_SONNET_MODEL: "k3.1-pro[1m]",
      ANTHROPIC_DEFAULT_OPUS_MODEL: "k3.1-pro[1m]",
      ANTHROPIC_DEFAULT_FABLE_MODEL: "k3.1-pro[1m]",
      CLAUDE_CODE_SUBAGENT_MODEL: "k3.1-pro[1m]",
      CLAUDE_CODE_EFFORT_LEVEL: "low",
    });
  });

  it("pins K2.7 for parent and subagents without selectable effort", () => {
    const session = createSession({ sessionId: "sess-kimi-k27" });

    session.sendMessage("Hello", {
      model: "kimi:kimi-for-coding-highspeed",
      thinkingLevel: "high",
    });

    const args = mockSpawn.mock.calls[0]?.[1] as string[];
    const spawnOptions = mockSpawn.mock.calls[0]?.[2] as { env?: Record<string, string> };
    expect(args).toEqual(expect.arrayContaining(["--model", "kimi-for-coding-highspeed"]));
    expect(args).not.toContain("--effort");
    expect(spawnOptions.env).toMatchObject({
      ANTHROPIC_MODEL: "kimi-for-coding-highspeed",
      CLAUDE_CODE_SUBAGENT_MODEL: "kimi-for-coding-highspeed",
    });
    expect(spawnOptions.env?.CLAUDE_CODE_EFFORT_LEVEL).toBeUndefined();
  });

  it("always includes CLAUDE_CODE_ENABLE_TASKS in env", () => {
    const session = createSession({ sessionId: "sess-think-default", command: "claude" });

    session.sendMessage("Hello");

    const spawnOpts = mockSpawn.mock.calls[0]?.[2] as { env?: Record<string, string> };
    expect(spawnOpts.env).toBeDefined();
    expect(spawnOpts.env!.CLAUDE_CODE_ENABLE_TASKS).toBe("true");
  });

  it("merges provider env overrides with existing process env", () => {
    const key = "TEST_KEEP_ENV";
    const previousValue = process.env[key];
    process.env[key] = "keep-me";

    try {
      const session = createSession({ sessionId: "sess-env-merge", command: "claude" });
      session.sendMessage("Hello", { thinkingLevel: "high" });

      const spawnOpts = mockSpawn.mock.calls[0]?.[2] as { env?: Record<string, string | undefined> };
      expect(spawnOpts.env?.[key]).toBe("keep-me");
      expect(spawnOpts.env?.CLAUDE_CODE_ENABLE_TASKS).toBe("true");
    } finally {
      if (previousValue === undefined) {
        delete process.env[key];
      } else {
        process.env[key] = previousValue;
      }
    }
  });

  it("uses --resume with pre-generated session ID on second message", () => {
    const session = createSession({ sessionId: "sess-2" });

    session.sendMessage("First");

    // Capture the pre-generated session ID from the first call's --session-id arg
    const firstArgs = mockSpawn.mock.calls[0][1] as string[];
    const sessionIdIdx = firstArgs.indexOf("--session-id");
    const preGeneratedId = firstArgs[sessionIdIdx + 1];

    mockProc._stdout.push(assistantLine("Hello"));
    mockProc._stdout.push(resultLine(preGeneratedId));
    mockProc._emitClose(0);

    // Create a new mock for second call
    const mockProc2 = createMockProcess();
    mockSpawn.mockReturnValue(mockProc2);

    session.sendMessage("Second");

    expect(mockSpawn).toHaveBeenCalledTimes(2);
    const secondArgs = mockSpawn.mock.calls[1][1] as string[];
    expect(secondArgs).toContain("--resume");
    expect(secondArgs).toContain(preGeneratedId);
    expect(secondArgs).not.toContain("--session-id");
  });

  it("uses Codex app-server for interactive Codex chat sessions", async () => {
    const session = createSession({ sessionId: "codex-app-chat" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hello Codex", {
      model: "codex:gpt-5.5",
      thinkingLevel: "low",
      outputStyle: "friendly",
    });

    expect(mockSpawn).toHaveBeenCalledWith(
      "codex",
      ["app-server", "--enable", "goals", "--listen", "stdio://"],
      expect.objectContaining({ stdio: ["pipe", "pipe", "pipe"] }),
    );

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    expect(threadStart.params).toMatchObject({
      cwd: "/tmp/test",
      approvalPolicy: "never",
      sandbox: "danger-full-access",
      model: "gpt-6.2-sol",
      personality: "friendly",
    });
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-app-1" },
    }));

    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    expect(turnStart.params).toMatchObject({
      threadId: "thread-app-1",
      cwd: "/tmp/test",
      approvalPolicy: "never",
      sandboxPolicy: { type: "dangerFullAccess" },
      model: "gpt-6.2-sol",
      effort: "low",
    });
    mockProc._stdout.push(appServerResponse(turnStart.id, {
      turn: { id: "turn-1" },
    }));

    mockProc._stdout.push(appServerNotification("item/agentMessage/delta", {
      threadId: "thread-app-1",
      turnId: "turn-1",
      itemId: "msg-1",
      delta: "Hi from app-server",
    }));
    mockProc._stdout.push(appServerNotification("thread/tokenUsage/updated", {
      threadId: "thread-app-1",
      turnId: "turn-1",
      tokenUsage: {
        last: {
          totalTokens: 42_000,
          inputTokens: 36_000,
          cachedInputTokens: 5_000,
          outputTokens: 900,
          reasoningOutputTokens: 100,
        },
        total: {
          totalTokens: 80_000,
          inputTokens: 70_000,
          cachedInputTokens: 8_000,
          outputTokens: 1_800,
          reasoningOutputTokens: 200,
        },
        modelContextWindow: 400_000,
      },
    }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-app-1",
      turn: { id: "turn-1", durationMs: 42, status: "completed" },
    }));

    const done = await waitForMessages(messages, "done");
    expect(done).toHaveLength(1);
    expect(done[0]).toMatchObject({
      inputTokens: 41_000,
      outputTokens: 900,
      contextUsedTokens: 42_000,
      contextWindowTokens: 400_000,
    });
    expect(messages).toContainEqual({
      type: "text_delta",
      sessionId: "codex-app-chat",
      text: "Hi from app-server",
      blockId: expect.any(String),
    });
    expect(session.metadata.providerSessionId).toBe("thread-app-1");
  });

  it("handles a spontaneous Codex app-server continuation after a completed user turn", async () => {
    const session = createSession({ sessionId: "codex-goal-continuation" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Start goal", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));
    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, { thread: { id: "thread-goal-1" } }));
    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(turnStart.id, { turn: { id: "turn-user-1" } }));
    mockProc._stdout.push(appServerNotification("item/agentMessage/delta", {
      threadId: "thread-goal-1",
      turnId: "turn-user-1",
      itemId: "msg-user-1",
      delta: "Initial answer.",
    }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-goal-1",
      turn: { id: "turn-user-1", status: "completed", durationMs: 10 },
    }));

    await waitForMessages(messages, "done");
    expect(session.status).toBe("idle");

    mockProc._stdout.push(appServerNotification("turn/started", {
      threadId: "thread-goal-1",
      turn: { id: "turn-goal-2" },
    }));

    const busy = await waitForMessages(messages, "status");
    expect(busy).toContainEqual(expect.objectContaining({
      type: "status",
      status: "busy",
      sessionId: "codex-goal-continuation",
      streaming: true,
      lockedProvider: "codex",
    }));

    mockProc._stdout.push(appServerNotification("item/agentMessage/delta", {
      threadId: "thread-goal-1",
      turnId: "turn-goal-2",
      itemId: "msg-goal-2",
      delta: "Continuation output.",
    }));
    mockProc._stdout.push(appServerNotification("item/started", {
      threadId: "thread-goal-1",
      item: {
        type: "commandExecution",
        id: "cmd-goal-2",
        command: "echo continuation",
        status: "inProgress",
      },
    }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-goal-1",
      turn: { id: "turn-goal-2", status: "completed", durationMs: 20 },
    }));

    const done = await waitForMessages(messages, "done", 2);
    expect(done).toHaveLength(2);
    expect(messages).toContainEqual({
      type: "text_delta",
      sessionId: "codex-goal-continuation",
      text: "Continuation output.",
      blockId: expect.any(String),
    });
    expect(messages).toContainEqual(expect.objectContaining({
      type: "agent_activity",
      sessionId: "codex-goal-continuation",
      activity: expect.objectContaining({
        id: "cmd-goal-2",
        kind: "command_execution",
        command: "echo continuation",
      }),
    }));
    expect(session.status).toBe("idle");

    const persisted = await session.getMessages();
    expect(persisted.filter((message) => message.role === "user")).toHaveLength(1);
    expect(persisted.filter((message) => message.role === "assistant")).toHaveLength(2);
    expect(persisted.at(-1)).toMatchObject({
      role: "assistant",
      content: "Continuation output.",
      agentActivities: [
        expect.objectContaining({
          id: "cmd-goal-2",
          kind: "command_execution",
        }),
      ],
    });
  });

  it("ignores duplicate Codex app-server completion notifications for a spontaneous turn", async () => {
    const session = createSession({ sessionId: "codex-goal-duplicate-completion" });
    session.sendMessage("Start goal", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));
    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, { thread: { id: "thread-dup-1" } }));
    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(turnStart.id, { turn: { id: "turn-user-1" } }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-dup-1",
      turn: { id: "turn-user-1", status: "completed", durationMs: 10 },
    }));
    await waitForCondition(() => session.status === "idle");

    mockProc._stdout.push(appServerNotification("turn/started", {
      threadId: "thread-dup-1",
      turn: { id: "turn-goal-dup" },
    }));
    await waitForCondition(() => session.status === "streaming");
    mockProc._stdout.push(appServerNotification("item/agentMessage/delta", {
      threadId: "thread-dup-1",
      turnId: "turn-goal-dup",
      itemId: "msg-goal-dup",
      delta: "Continuation once.",
    }));
    const completion = appServerNotification("turn/completed", {
      threadId: "thread-dup-1",
      turn: { id: "turn-goal-dup", status: "completed", durationMs: 20 },
    });
    mockProc._stdout.push(completion);
    mockProc._stdout.push(completion);

    await waitForCondition(() => session.status === "idle");

    const persisted = await session.getMessages();
    expect(persisted.filter((message) => message.role === "assistant")).toHaveLength(1);
    expect(persisted.at(-1)).toMatchObject({
      role: "assistant",
      content: "Continuation once.",
    });
  });

  it("stops an active spontaneous Codex app-server continuation", async () => {
    const session = createSession({ sessionId: "codex-goal-stop" });
    session.sendMessage("Start goal", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));
    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, { thread: { id: "thread-stop-1" } }));
    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(turnStart.id, { turn: { id: "turn-user-1" } }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-stop-1",
      turn: { id: "turn-user-1", status: "completed", durationMs: 10 },
    }));

    await waitForStdinMethod(mockProc, "turn/start");
    await waitForCondition(() => session.status !== "streaming");

    mockProc._stdout.push(appServerNotification("turn/started", {
      threadId: "thread-stop-1",
      turn: { id: "turn-goal-stop" },
    }));
    await waitForCondition(() => session.status === "streaming");

    session.stop();

    const interrupt = await waitForStdinMethod(mockProc, "turn/interrupt");
    expect(interrupt.params).toMatchObject({
      threadId: "thread-stop-1",
      turnId: "turn-goal-stop",
    });
    mockProc._stdout.push(appServerResponse(interrupt.id, {}));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-stop-1",
      turn: { id: "turn-goal-stop", status: "interrupted", durationMs: 5 },
    }));
    await waitForCondition(() => session.status !== "streaming");
  });

  it("reports Codex app-server debug args with goals enabled", () => {
    const resolved = providerRegistry.resolveProvider("codex:gpt-5.5");

    const selection = createAgentRunner({
      cwd: "/tmp/test",
      content: "Hello Codex",
      msgOptions: { model: "codex:gpt-5.5" },
      resolved,
      isFirstMessage: true,
      skipPermissions: true,
      sessionKind: "chat",
    });

    expect(selection.debug).toEqual({
      command: "codex",
      args: ["app-server", "--enable", "goals", "--listen", "stdio://"],
    });
  });

  it("uses Codex app-server for Brain chat sessions", () => {
    const resolved = providerRegistry.resolveProvider("codex:gpt-5.5");

    const selection = createAgentRunner({
      cwd: "/tmp/brain",
      content: "Hello Brain",
      msgOptions: { model: "codex:gpt-5.5" },
      resolved,
      isFirstMessage: true,
      skipPermissions: true,
      sessionKind: "brain",
    });

    expect(selection.protocol).toBe("codex_app_server");
    expect(selection.debug).toEqual({
      command: "codex",
      args: ["app-server", "--enable", "goals", "--listen", "stdio://"],
    });
  });

  it("surfaces failed Codex app-server turns as errors instead of done", async () => {
    const session = createSession({ sessionId: "codex-app-failed-turn" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Fail please", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-app-failed" },
    }));

    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(turnStart.id, {
      turn: { id: "turn-failed" },
    }));
    mockProc._stdout.push(appServerNotification("item/agentMessage/delta", {
      threadId: "thread-app-failed",
      turnId: "turn-failed",
      itemId: "failed-partial",
      delta: "Partial answer",
    }));

    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-app-failed",
      turn: {
        id: "turn-failed",
        durationMs: 7,
        status: "failed",
        error: {
          message: "Codex failed",
          additionalDetails: "backend exploded",
        },
      },
    }));

    const errors = await waitForMessages(messages, "error");
    expect(errors).toHaveLength(1);
    expect(errors[0]).toEqual({
      type: "error",
      sessionId: "codex-app-failed-turn",
      message: "Codex failed: backend exploded",
    });
    expect(messages.some((msg) => msg.type === "done")).toBe(false);
    expect(messages.some((msg) => msg.type === "cancelled")).toBe(false);
    expect(session.status).toBe("error");
    expect(session.metadata.assistantMessageCount).toBe(1);
  });

  it("waits for Codex app-server turn completion after protocol error notifications", async () => {
    const session = createSession({ sessionId: "codex-app-error-notification" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Fail with notification", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-app-error-notification" },
    }));

    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(turnStart.id, {
      turn: { id: "turn-error-notification" },
    }));

    mockProc._stdout.push(appServerNotification("error", {
      threadId: "thread-app-error-notification",
      turnId: "turn-error-notification",
      error: {
        message: "Rate limited",
        additionalDetails: "try again later",
      },
      willRetry: false,
    }));
    await new Promise((resolve) => setTimeout(resolve, 0));

    expect(messages.some((msg) => msg.type === "error")).toBe(false);
    expect(messages.some((msg) => msg.type === "cancelled")).toBe(false);

    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-app-error-notification",
      turn: {
        id: "turn-error-notification",
        durationMs: 9,
        status: "failed",
        error: null,
      },
    }));

    const errors = await waitForMessages(messages, "error");
    expect(errors).toHaveLength(1);
    expect(errors[0]).toEqual({
      type: "error",
      sessionId: "codex-app-error-notification",
      message: "Rate limited: try again later",
    });
    expect(messages.some((msg) => msg.type === "cancelled")).toBe(false);
    expect(session.metadata.assistantMessageCount).toBe(0);
  });

  it("treats Codex app-server interrupted turns without a local stop as errors", async () => {
    const session = createSession({ sessionId: "codex-app-interrupted-without-stop" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Interrupt externally", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-app-interrupted" },
    }));

    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(turnStart.id, {
      turn: { id: "turn-interrupted" },
    }));

    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-app-interrupted",
      turn: { id: "turn-interrupted", durationMs: 8, status: "interrupted" },
    }));

    const errors = await waitForMessages(messages, "error");
    expect(errors).toHaveLength(1);
    expect(errors[0]).toEqual({
      type: "error",
      sessionId: "codex-app-interrupted-without-stop",
      message: "Codex app-server turn was interrupted.",
    });
    expect(messages.some((msg) => msg.type === "done")).toBe(false);
    expect(messages.some((msg) => msg.type === "cancelled")).toBe(false);
    expect(session.status).toBe("error");
  });

  it("reuses Codex app-server without duplicating stream listeners", async () => {
    const session = createSession({ sessionId: "codex-app-reuse" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("First", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-app-reuse" },
    }));

    const firstTurnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(firstTurnStart.id, {
      turn: { id: "turn-1" },
    }));
    mockProc._stdout.push(appServerNotification("item/agentMessage/delta", {
      threadId: "thread-app-reuse",
      turnId: "turn-1",
      itemId: "msg-1",
      delta: "First answer",
    }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-app-reuse",
      turn: { id: "turn-1", durationMs: 10, status: "completed" },
    }));

    await waitForMessages(messages, "done");

    session.sendMessage("Second", { model: "codex:gpt-5.5" });

    expect(mockSpawn).toHaveBeenCalledTimes(1);
    const threadResume = await waitForStdinMethod(mockProc, "thread/resume");
    expect(threadResume.params).toMatchObject({
      threadId: "thread-app-reuse",
      cwd: "/tmp/test",
      approvalPolicy: "never",
      sandbox: "danger-full-access",
      model: "gpt-6.2-sol",
    });
    mockProc._stdout.push(appServerResponse(threadResume.id, {
      thread: { id: "thread-app-reuse" },
    }));
    expect(countStdinMethod(mockProc, "thread/resume")).toBe(1);

    const secondTurnStart = await waitForStdinMethod(mockProc, "turn/start", 2);
    expect(secondTurnStart.params).toMatchObject({
      threadId: "thread-app-reuse",
      input: [{ type: "text", text: "Second", text_elements: [] }],
    });
    mockProc._stdout.push(appServerResponse(secondTurnStart.id, {
      turn: { id: "turn-2" },
    }));
    mockProc._stdout.push(appServerNotification("item/agentMessage/delta", {
      threadId: "thread-app-reuse",
      turnId: "turn-2",
      itemId: "msg-2",
      delta: "Second answer",
    }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-app-reuse",
      turn: { id: "turn-2", durationMs: 11, status: "completed" },
    }));

    await waitForMessages(messages, "done", 2);

    const textDeltas = messages.filter(
      (msg): msg is Extract<WsOutgoing, { type: "text_delta" }> => msg.type === "text_delta",
    );
    expect(textDeltas.map((msg) => msg.text)).toEqual(["First answer", "Second answer"]);
  });

  it("dispose closes the Codex app-server process after a completed turn", async () => {
    // Anti-leak guarantee on a real session (not a mock): dispose() must kill the
    // long-lived app-server process. Path: dispose -> stop("park") ->
    // CodexAppServerRunner.close() -> JsonRpcStdioClient.close() -> kill("SIGTERM").
    const session = createSession({ sessionId: "codex-app-dispose" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    await establishCodexThread(session, messages, "thread-app-dispose", "turn-dispose");
    expect(mockProc.kill).not.toHaveBeenCalled();

    await session.dispose();

    expect(mockProc.kill).toHaveBeenCalledWith("SIGTERM");
  });

  it("starts a new Codex app-server turn after an interrupted stop", async () => {
    const session = createSession({ sessionId: "codex-app-stop-restart" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Long task", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-after-stop" },
    }));

    const firstTurnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(firstTurnStart.id, {
      turn: { id: "turn-stop-1" },
    }));
    await new Promise((resolve) => setTimeout(resolve, 0));

    session.stop();

    const interrupt = await waitForStdinMethod(mockProc, "turn/interrupt");
    expect(interrupt.params).toMatchObject({
      threadId: "thread-after-stop",
      turnId: "turn-stop-1",
    });
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-after-stop",
      turn: { id: "turn-stop-1", durationMs: 12, status: "interrupted" },
    }));

    const cancelled = await waitForMessages(messages, "cancelled");
    expect(cancelled).toHaveLength(1);

    session.sendMessage("Second after stop", { model: "codex:gpt-5.5" });

    const threadResume = await waitForStdinMethod(mockProc, "thread/resume");
    expect(threadResume.params).toMatchObject({
      threadId: "thread-after-stop",
      sandbox: "danger-full-access",
    });
    mockProc._stdout.push(appServerResponse(threadResume.id, {
      thread: { id: "thread-after-stop" },
    }));

    const secondTurnStart = await waitForStdinMethod(mockProc, "turn/start", 2);
    expect(secondTurnStart.params).toMatchObject({
      threadId: "thread-after-stop",
      input: [{ type: "text", text: "Second after stop", text_elements: [] }],
    });
    mockProc._stdout.push(appServerResponse(secondTurnStart.id, {
      turn: { id: "turn-stop-2" },
    }));
    mockProc._stdout.push(appServerNotification("item/agentMessage/delta", {
      threadId: "thread-after-stop",
      turnId: "turn-stop-2",
      itemId: "msg-after-stop",
      delta: "Restarted",
    }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-after-stop",
      turn: { id: "turn-stop-2", durationMs: 13, status: "completed" },
    }));

    const done = await waitForMessages(messages, "done");
    expect(done).toHaveLength(1);
    expect(messages).toContainEqual({
      type: "text_delta",
      sessionId: "codex-app-stop-restart",
      text: "Restarted",
      blockId: expect.any(String),
    });
  });

  it("does not let a stale Codex app-server interrupt timeout close the next turn", async () => {
    const session = createSession({ sessionId: "codex-app-stale-stop-timeout" });

    session.sendMessage("Long task", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-stale-timeout" },
    }));

    const firstTurnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(firstTurnStart.id, {
      turn: { id: "turn-stale-1" },
    }));
    await new Promise((resolve) => setTimeout(resolve, 0));

    vi.useFakeTimers();
    try {
      session.stop();

      const interrupt = getStdinMethod(mockProc, "turn/interrupt");
      expect(interrupt.params).toMatchObject({
        threadId: "thread-stale-timeout",
        turnId: "turn-stale-1",
      });
      mockProc._stdout.push(appServerNotification("turn/completed", {
        threadId: "thread-stale-timeout",
        turn: { id: "turn-stale-1", durationMs: 12, status: "interrupted" },
      }));

      expect(session.status).toBe("error");

      session.sendMessage("Continue after first stop", { model: "codex:gpt-5.5" });
      for (let i = 0; i < 5; i++) await Promise.resolve();

      try {
        const threadResume = getStdinMethod(mockProc, "thread/resume");
        mockProc._stdout.push(appServerResponse(threadResume.id, {
          thread: { id: "thread-stale-timeout" },
        }));
        for (let i = 0; i < 5; i++) await Promise.resolve();
      } catch {
        // The reused app-server already knows the thread when no provider session ID has been persisted yet.
      }

      const secondTurnStart = getStdinMethod(mockProc, "turn/start", 2);
      mockProc._stdout.push(appServerResponse(secondTurnStart.id, {
        turn: { id: "turn-stale-2" },
      }));

      await vi.advanceTimersByTimeAsync(5000);

      expect(mockProc.kill).not.toHaveBeenCalled();
      expect(session.status).toBe("streaming");
    } finally {
      vi.useRealTimers();
    }
  });

  it("starts a fresh Codex app-server thread after a forced close before provider session persistence", async () => {
    const session = createSession({ sessionId: "codex-app-forced-close-restart" });

    session.sendMessage("Long task", { model: "codex:gpt-5.5" });

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-before-forced-close" },
    }));

    const firstTurnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(firstTurnStart.id, {
      turn: { id: "turn-before-forced-close" },
    }));
    await new Promise((resolve) => setTimeout(resolve, 0));

    vi.useFakeTimers();
    try {
      // Forced close now finalizes the turn as a cancellation (terminal result)
      // instead of emitting an "error" event.
      const forcedClose = new Promise<void>((resolve) => {
        session.on("message", (msg) => {
          if (msg.type === "cancelled") resolve();
        });
      });
      session.stop();
      await vi.advanceTimersByTimeAsync(5000);
      await forcedClose;

      expect(mockProc.kill).toHaveBeenCalledTimes(1);
      expect(session.metadata.providerSessionId).toBeUndefined();
      expect(session.status).toBe("error");
      vi.useRealTimers();

      const restartedProc = createMockProcess();
      mockSpawn.mockReturnValue(restartedProc);

      session.sendMessage("Continue after forced close", { model: "codex:gpt-5.5" });

      const restartedInit = await waitForStdinMethod(restartedProc, "initialize");
      restartedProc._stdout.push(appServerResponse(restartedInit.id, {
        userAgent: "codex-test",
        codexHome: "/tmp/codex",
        platformFamily: "unix",
        platformOs: "linux",
      }));

      const restartedThreadStart = await waitForStdinMethod(restartedProc, "thread/start");
      expect(restartedThreadStart.params).toMatchObject({
        cwd: "/tmp/test",
        approvalPolicy: "never",
        sandbox: "danger-full-access",
        model: "gpt-6.2-sol",
      });
      expect(countStdinMethod(restartedProc, "thread/resume")).toBe(0);
    } finally {
      vi.useRealTimers();
    }
  });

  it("runs Codex automations through the app-server", () => {
    const resolved = providerRegistry.resolveProvider("codex:gpt-5.5");

    const selection = createAgentRunner({
      cwd: "/tmp/test",
      content: "Run automation",
      msgOptions: { model: "codex:gpt-5.5" },
      resolved,
      isFirstMessage: true,
      skipPermissions: true,
      sessionKind: "automation",
    });

    expect(selection.protocol).toBe("codex_app_server");
    expect(selection.debug.command).toBe("codex");
    expect(selection.debug.args).toContain("app-server");
    expect(selection.debug.args).not.toContain("exec");
  });

  it("emits text_delta for assistant text", () => {
    const session = createSession({ sessionId: "sess-text-delta" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Hello!"));

    const textDeltas = messages.filter((m) => m.type === "text_delta");
    expect(textDeltas).toHaveLength(1);
    expect(textDeltas[0]).toEqual({ type: "text_delta", sessionId: "sess-text-delta", text: "Hello!", blockId: "text:msg-1:0" });
  });

  it("preserves interleaved block order and stable identity through updates, snapshots and reload", async () => {
    const session = createSession({ sessionId: "chronological-turn" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));
    session.sendMessage("Inspect and explain");
    expect(session.getStreamingSnapshot()?.timeline).toEqual([]);

    const emitBlocks = (id: string, content: unknown[], parent?: string) => {
      mockProc._stdout.push(JSON.stringify({
        type: "assistant", parent_tool_use_id: parent,
        message: { id, role: "assistant", content },
      }) + "\n");
    };
    emitBlocks("intro", [{ type: "text", text: "Checking " }]);
    emitBlocks("tools", [{ type: "tool_use", id: "read", name: "Read", input: { file_path: "a.ts" } }]);
    emitBlocks("intro", [{ type: "text", text: "configuration." }]);
    emitBlocks("thought", [{ type: "thinking", thinking: "Need validation." }]);
    emitBlocks("answer", [{ type: "text", text: "Here is the result." }]);
    emitBlocks("tools", [{ type: "tool_use", id: "read", name: "Read", input: { file_path: "b.ts" } }]);
    emitBlocks("child", [
      { type: "text", text: "Private child progress" },
      { type: "thinking", thinking: "Private child reasoning" },
      { type: "tool_use", id: "child-read", name: "Read", input: {} },
    ], "read");

    mockProc._stdout.push(JSON.stringify({
      type: "user", message: { role: "user", content: [
        { type: "tool_result", tool_use_id: "read", content: "Permission denied", is_error: true },
      ] },
    }) + "\n");
    expect(messages).toContainEqual({
      type: "tool_result", sessionId: "chronological-turn", toolUseId: "read", output: "Permission denied", isError: true,
    });

    const expected = [
      { type: "text", id: "text:intro:0", text: "Checking configuration." },
      { type: "tool", id: "read" },
      { type: "reasoning", id: "reasoning:thought:0" },
      { type: "text", id: "text:answer:0", text: "Here is the result." },
    ];
    const snapshot = session.getStreamingSnapshot()!;
    expect(snapshot.timeline).toEqual(expected);
    expect(snapshot.toolCalls.find((tool) => tool.id === "child-read")?.parentToolUseId).toBe("read");
    const anchors = messages.filter((msg) => msg.type === "timeline_entry");
    expect(anchors).toHaveLength(4);
    expect(anchors.every((msg) => msg.messageId === snapshot.messageId)).toBe(true);
    expect(anchors[0].entry).toEqual({ type: "text", id: "text:intro:0", text: "" });
    snapshot.timeline[0] = { type: "text", id: "changed", text: "changed" };
    expect(session.getStreamingSnapshot()?.timeline).toEqual(expected);

    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);
    await session.drain();
    const loaded = await ConversationSession.load({
      cwd: "/tmp/test", dataDir: tempDir, workspaceId: "ws-test", sessionId: "chronological-turn",
    });
    const assistant = (await loaded.getMessages()).find((msg) => msg.role === "assistant")!;
    expect(assistant.id).toBe(snapshot.messageId);
    expect(assistant.timeline).toEqual(expected);
    expect(assistant.toolCalls?.find((tool) => tool.id === "read")?.isError).toBe(true);
    expect(assistant.content).toBe("Checking configuration.Here is the result.");
  });

  it("preserves failed server Bash results through live events, snapshots and reload", async () => {
    const session = createSession({ sessionId: "server-bash-failure" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));
    session.sendMessage("Run the command");
    mockProc._stdout.push(JSON.stringify({
      type: "assistant",
      message: {
        id: "server-bash-message",
        role: "assistant",
        content: [
          { type: "server_tool_use", id: "server-bash", name: "bash_code_execution", input: { command: "exit 1" } },
          {
            type: "bash_code_execution_tool_result",
            tool_use_id: "server-bash",
            content: { type: "bash_code_execution_result", stdout: "", stderr: "", return_code: 1, content: [] },
          },
        ],
      },
    }) + "\n");

    expect(messages).toContainEqual({
      type: "tool_result", sessionId: "server-bash-failure", toolUseId: "server-bash", output: "exit code: 1", isError: true,
    });
    expect(session.getStreamingSnapshot()?.toolCalls).toEqual([
      expect.objectContaining({ id: "server-bash", name: "Bash", isError: true }),
    ]);

    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);
    await session.drain();
    const loaded = await ConversationSession.load({
      cwd: "/tmp/test", dataDir: tempDir, workspaceId: "ws-test", sessionId: "server-bash-failure",
    });
    const assistant = (await loaded.getMessages()).find((msg) => msg.role === "assistant")!;
    expect(assistant.toolCalls).toEqual([
      expect.objectContaining({ id: "server-bash", name: "Bash", isError: true }),
    ]);
  });

  it("emits user_message when a turn starts", () => {
    const session = createSession({ sessionId: "sess-user-evt" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hello from user", undefined, undefined, undefined, undefined, "local-abc123");

    const userEvents = messages.filter((m) => m.type === "user_message");
    expect(userEvents).toHaveLength(1);
    if (userEvents[0].type === "user_message") {
      expect(userEvents[0].message).toMatchObject({
        sessionId: "sess-user-evt",
        role: "user",
        content: "Hello from user",
        clientMessageId: "local-abc123",
      });
    }
  });

  it("emits tool_use for assistant tool calls", () => {
    const session = createSession({ sessionId: "sess-tool-use" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Read a file");
    mockProc._stdout.push(
      assistantLine("Let me read that.", { id: "toolu_abc", name: "Read", input: { file_path: "/foo" } }),
    );

    const toolUses = messages.filter((m) => m.type === "tool_use");
    expect(toolUses).toHaveLength(1);
    expect(toolUses[0]).toEqual({
      type: "tool_use",
      sessionId: "sess-tool-use",
      id: "toolu_abc",
      name: "Read",
      input: JSON.stringify({ file_path: "/foo" }, null, 2),
    });
  });

  it("emits tool_result for user messages", () => {
    const session = createSession({ sessionId: "sess-tool-result" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Read a file");
    mockProc._stdout.push(userLine([{ tool_use_id: "toolu_abc", content: "file contents" }]));

    const toolResults = messages.filter((m) => m.type === "tool_result");
    expect(toolResults).toHaveLength(1);
    expect(toolResults[0]).toEqual({
      type: "tool_result",
      sessionId: "sess-tool-result",
      toolUseId: "toolu_abc",
      output: "file contents",
    });
  });

  it("assigns parentToolUseId for nested sub-tools from the native parent_tool_use_id", () => {
    const session = createSession();
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Run nested tools");

    // Mirror the real CLI stream: each sidechain message carries its parent
    // Task/Agent id; top-level tools carry none. (read-child nests under
    // task-child, which nests under task-root; grep-root is back at task-root.)
    mockProc._stdout.push(
      assistantToolUseLine({ id: "task-root", name: "Task", input: { prompt: "Root task" } }),
    );
    mockProc._stdout.push(
      assistantToolUseLine({ id: "task-child", name: "Task", input: { prompt: "Child task" } }, "task-root"),
    );
    mockProc._stdout.push(
      assistantToolUseLine({ id: "read-child", name: "Read", input: { file_path: "/tmp/a.ts" } }, "task-child"),
    );
    mockProc._stdout.push(userLine([{ tool_use_id: "read-child", content: "read done" }]));
    mockProc._stdout.push(userLine([{ tool_use_id: "task-child", content: "child done" }]));
    mockProc._stdout.push(
      assistantToolUseLine({ id: "grep-root", name: "Grep", input: { pattern: "TODO" } }, "task-root"),
    );
    mockProc._stdout.push(userLine([{ tool_use_id: "grep-root", content: "grep done" }]));
    mockProc._stdout.push(userLine([{ tool_use_id: "task-root", content: "root done" }]));
    mockProc._stdout.push(
      assistantToolUseLine({ id: "bash-plain", name: "Bash", input: { command: "pwd" } }),
    );

    const toolUses = messages.filter((m) => m.type === "tool_use");
    expect(toolUses).toHaveLength(5);
    expect(toolUses[0]).toMatchObject({ id: "task-root", parentToolUseId: undefined });
    expect(toolUses[1]).toMatchObject({ id: "task-child", parentToolUseId: "task-root" });
    expect(toolUses[2]).toMatchObject({ id: "read-child", parentToolUseId: "task-child" });
    expect(toolUses[3]).toMatchObject({ id: "grep-root", parentToolUseId: "task-root" });
    expect(toolUses[4]).toMatchObject({ id: "bash-plain", parentToolUseId: undefined });
  });

  it("emits thinking events", () => {
    const session = createSession({ sessionId: "sess-thinking" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Think about this");
    mockProc._stdout.push(thinkingAssistantLine("Hmm, let me think...", "Here's my answer."));

    const thinkingMsgs = messages.filter((m) => m.type === "thinking");
    expect(thinkingMsgs).toHaveLength(1);
    expect(thinkingMsgs[0]).toEqual({
      type: "thinking",
      sessionId: "sess-thinking",
      blockId: "reasoning:msg-1:0",
      segments: [{ id: "reasoning:msg-1:0:0", body: "Hmm, let me think..." }],
    });
  });

  it("streams per-block parsed reasoning and drops redacted blocks", () => {
    const session = createSession({ sessionId: "reasoning-segments-live" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Think in phases");
    mockProc._stdout.push(reasoningAssistantLine("reasoning-1", [
      { type: "thinking", thinking: "Inspect " },
      { type: "redacted_thinking", data: "encrypted" },
    ]));
    mockProc._stdout.push(reasoningAssistantLine("reasoning-1", [
      { type: "thinking", thinking: "state" },
    ]));
    mockProc._stdout.push(reasoningAssistantLine("reasoning-2", [
      { type: "thinking", thinking: "Check clients" },
    ]));

    const thinkingMsgs = messages.filter((msg) => msg.type === "thinking");
    // Each delta re-emits only the parsed thoughts of the block it touched;
    // clients merge by blockId.
    expect(thinkingMsgs.map((msg) => msg.type === "thinking" ? [msg.blockId, msg.segments] : [])).toEqual([
      ["reasoning:reasoning-1:0", [{ id: "reasoning:reasoning-1:0:0", body: "Inspect" }]],
      ["reasoning:reasoning-1:0", [{ id: "reasoning:reasoning-1:0:0", body: "Inspect state" }]],
      ["reasoning:reasoning-2:0", [{ id: "reasoning:reasoning-2:0:0", body: "Check clients" }]],
    ]);
    expect(session.getStreamingSnapshot()).toMatchObject({
      reasoningSegments: [
        { id: "reasoning:reasoning-1:0:0", body: "Inspect state" },
        { id: "reasoning:reasoning-2:0:0", body: "Check clients" },
      ],
    });
  });

  it("emits done on successful process close", async () => {
    const session = createSession();
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Hello!"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const doneMsgs = messages.filter((m) => m.type === "done");
    expect(doneMsgs).toHaveLength(1);
    expect(doneMsgs[0]).toEqual(expect.objectContaining({
      type: "done",
      sessionId: session.sessionId,
    }));
    expect(session.status).toBe("idle");
  });

  it("tracks streamingStartedAt while streaming and resets it on close", async () => {
    const session = createSession();
    const nowSpy = vi.spyOn(Date, "now").mockReturnValue(1_700_000_000_000);

    expect(session.streamingStartedAt).toBeNull();

    session.sendMessage("Hi");
    expect(session.status).toBe("streaming");
    expect(session.streamingStartedAt).toBe(1_700_000_000_000);

    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);
    await session.drain();

    expect(session.status).toBe("idle");
    expect(session.streamingStartedAt).toBeNull();
    nowSpy.mockRestore();
  });

  it("emits cancelled on non-zero exit while streaming", async () => {
    const session = createSession();
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Partial..."));
    mockProc._emitClose(1);

    await session.drain();

    const cancelledMsgs = messages.filter((m) => m.type === "cancelled");
    expect(cancelledMsgs).toHaveLength(1);
    expect(cancelledMsgs[0]).toEqual(expect.objectContaining({ sessionId: session.sessionId }));
  });

  it("stop() kills the process", () => {
    const session = createSession();
    session.sendMessage("Hi");
    session.stop();
    expect(mockProc.kill).toHaveBeenCalledWith("SIGTERM");
  });

  it("stop('park') does not surface cancelled or synthetic interruption when no output exists", async () => {
    const session = createSession({ sessionId: "park-no-cancel" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    session.stop("park");
    mockProc._emitClose(1);

    await session.drain();

    expect(messages.some((m) => m.type === "cancelled")).toBe(false);
    expect(messages.some((m) => m.type === "done")).toBe(false);

    const messagesPath = join(tempDir, "sessions", "park-no-cancel", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    expect(lines).toHaveLength(1);
    const onlyMsg = JSON.parse(lines[0]);
    expect(onlyMsg).toMatchObject({ role: "user", content: "Hi" });
  });

  it("rejects concurrent messages while streaming", () => {
    const session = createSession();
    session.sendMessage("First");
    expect(() => session.sendMessage("Second")).toThrow("Already streaming");
  });

  it("allows new message after previous one completes", () => {
    const session = createSession();

    session.sendMessage("First");
    mockProc._stdout.push(resultLine("sess-x"));
    mockProc._emitClose(0);

    const mockProc2 = createMockProcess();
    mockSpawn.mockReturnValue(mockProc2);

    expect(() => session.sendMessage("Second")).not.toThrow();
    expect(session.status).toBe("streaming");
  });

  it("handles spawn error", async () => {
    const session = createSession();
    const errorPromise = new Promise<Error>((resolve) => {
      session.on("error", resolve);
    });

    session.sendMessage("Hi");
    expect(session.streamingStartedAt).not.toBeNull();
    mockProc.emit("error", new Error("spawn failed"));

    const err = await errorPromise;
    expect(err.message).toBe("spawn failed");
    expect(session.status).toBe("error");
    expect(session.streamingStartedAt).toBeNull();
  });

  it("flushes parser on process close", () => {
    const session = createSession();
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");

    // Send assistant data without trailing newline
    const line = JSON.stringify({
      type: "assistant",
      message: { id: "msg-1", role: "assistant", content: [{ type: "text", text: "flushed" }] },
    });
    mockProc._stdout.push(line); // no newline

    const textDeltas = messages.filter((m) => m.type === "text_delta");
    expect(textDeltas).toHaveLength(0); // buffered

    mockProc._emitClose(0); // flush happens here
    const afterFlush = messages.filter((m) => m.type === "text_delta");
    expect(afterFlush).toHaveLength(1);
  });

  it("stop() is a no-op when not streaming", () => {
    const session = createSession();
    expect(() => session.stop()).not.toThrow();
  });

  it("emits error messages from stderr", () => {
    const session = createSession();
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stderr.push("something went wrong");

    const errors = messages.filter((m) => m.type === "error");
    expect(errors).toHaveLength(1);
    if (errors[0].type === "error") {
      expect(errors[0].message).toContain("stderr:");
      expect(errors[0].message).toContain("something went wrong");
    }
  });

  it("suppresses the benign claude.ai connectors stderr notice but keeps real errors", () => {
    const session = createSession();
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stderr.push("⚠ claude.ai connectors are disabled because ANTHROPIC_API_KEY or another auth source is set and takes precedence over your claude.ai login · Unset it to load your organization's connectors");
    expect(messages.filter((m) => m.type === "error")).toHaveLength(0);

    mockProc._stderr.push("⚠ claude.ai connectors are disabled because ANTHROPIC_API_KEY is set\nreal failure");
    const errors = messages.filter((m) => m.type === "error");
    expect(errors).toHaveLength(1);
    if (errors[0].type === "error") {
      expect(errors[0].message).toContain("real failure");
      expect(errors[0].message).not.toContain("connectors");
    }
  });

  it("suppresses the benign Kimi unrecognized-model notice but keeps real errors", () => {
    const session = createSession();
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi", { model: "kimi:k3" });
    mockProc._stderr.push(KIMI_UNRECOGNIZED_MODEL_WARNING);
    expect(messages.filter((m) => m.type === "error")).toHaveLength(0);

    mockProc._stderr.push(`${KIMI_UNRECOGNIZED_MODEL_WARNING}\nreal failure`);
    const errors = messages.filter((m) => m.type === "error");
    expect(errors).toHaveLength(1);
    if (errors[0].type === "error") {
      expect(errors[0].message).toContain("real failure");
      expect(errors[0].message).not.toContain("unrecognized_model");
    }
  });

  it("defaults command to claude", () => {
    const session = createSession();
    session.sendMessage("Hi");
    expect(mockSpawn).toHaveBeenCalledWith(
      "claude",
      expect.any(Array),
      expect.any(Object),
    );
  });

  it("uses custom command when provided", () => {
    const session = createSession({ command: "bash" });
    session.sendMessage("Hi");
    expect(mockSpawn).toHaveBeenCalledWith(
      "bash",
      expect.any(Array),
      expect.any(Object),
    );
  });

  it("exposes metadata with correct workspaceId", () => {
    const session = createSession();
    expect(session.metadata.workspaceId).toBe("ws-test");
    expect(session.metadata.assistantMessageCount).toBe(0);
    expect(session.metadata.readAssistantMessageCount).toBe(0);
    expect(session.metadata.sessionId).toBe(session.sessionId);
  });

  it("persists cancelled message with cancelled flag", async () => {
    const session = createSession({ sessionId: "cancel-persist" });

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Partial response"));
    mockProc._emitClose(1); // non-zero = cancelled

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "cancel-persist", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);

    expect(lines.length).toBe(2);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.cancelled).toBe(true);
    expect(session.metadata.assistantMessageCount).toBe(1);
  });

  it.each(["user cancellation", "process failure"] as const)(
    "isolates a new timeline while %s completion is still being persisted",
    async (cause) => {
      const session = createSession({ sessionId: "timeline-interrupted-restart" });
      const events: WsOutgoing[] = [];
      session.on("message", (event) => events.push(event));
      session.sendMessage("First turn");
      mockProc._stdout.push(assistantLine("Partial response", { id: "first-tool", name: "Read", input: {} }));
      const firstSnapshot = session.getStreamingSnapshot()!;
      if (cause === "user cancellation") session.stop();
      mockProc._emitClose(1);

      // No await: the first completion is queued behind asynchronous disk work
      // while the next turn replaces every live accumulator.
      expect(events.some((event) => event.type === "cancelled")).toBe(false);
      const secondProcess = createMockProcess();
      mockSpawn.mockReturnValue(secondProcess);
      session.sendMessage("Second turn");
      const secondStart = session.getStreamingSnapshot()!;
      expect(secondStart.messageId).not.toBe(firstSnapshot.messageId);
      expect(secondStart.timeline).toEqual([]);
      expect(secondStart.toolCalls).toEqual([]);
      secondProcess._stdout.push(assistantLine("Fresh response"));
      const secondSnapshot = session.getStreamingSnapshot()!;
      expect(secondSnapshot.timeline).toEqual([
        { type: "text", id: "text:msg-1:0", text: "Fresh response" },
      ]);
      secondProcess._stdout.push(resultLine());
      secondProcess._emitClose(0);
      await session.drain();

      const loaded = await ConversationSession.load({
        cwd: "/tmp/test", dataDir: tempDir, workspaceId: "ws-test", sessionId: session.sessionId,
      });
      const assistants = (await loaded.getMessages()).filter((message) => message.role === "assistant");
      expect(assistants).toHaveLength(2);
      expect(assistants[0]).toMatchObject({
        id: firstSnapshot.messageId, timeline: firstSnapshot.timeline, content: "Partial response", cancelled: true,
      });
      expect(assistants[1]).toMatchObject({
        id: secondSnapshot.messageId, timeline: secondSnapshot.timeline, content: "Fresh response",
      });
      expect(assistants[1].cancelled).toBeUndefined();
      expect(assistants[1].toolCalls).toBeUndefined();
    },
  );

  it("persists an explicit interruption message when cancelled before any output", async () => {
    const session = createSession({ sessionId: "cancel-no-output" });

    session.sendMessage("Hi");
    mockProc._emitClose(1); // non-zero = cancelled

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "cancel-no-output", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);

    expect(lines.length).toBe(2);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg).toMatchObject({
      role: "assistant",
      cancelled: true,
      content: "Generation interrupted before any output.",
    });
    expect(assistantMsg.errorDetail).toContain("exit code 1");
  });

  it("persists stderr in cancellation diagnostics", async () => {
    const session = createSession({ sessionId: "cancel-with-stderr" });

    session.sendMessage("Hi");
    mockProc._stderr.push("permission denied");
    mockProc._emitClose(1); // non-zero = cancelled

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "cancel-with-stderr", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);

    expect(lines.length).toBe(2);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg).toMatchObject({
      role: "assistant",
      cancelled: true,
      content: "Generation interrupted before any output.",
    });
    expect(assistantMsg.errorDetail).toContain("exit code 1");
    expect(assistantMsg.errorDetail).toContain("stderr: permission denied");
  });

  it("does not persist the benign Kimi model notice in cancellation diagnostics", async () => {
    const session = createSession({ sessionId: "cancel-kimi-model-notice" });

    session.sendMessage("Hi", { model: "kimi:k3" });
    mockProc._stderr.push(KIMI_UNRECOGNIZED_MODEL_WARNING);
    mockProc._emitClose(143);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "cancel-kimi-model-notice", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.cancelled).toBe(true);
    expect(assistantMsg.errorDetail).toBe("exit code 143");
  });

  it("persists user message on send", async () => {
    const session = createSession({ sessionId: "persist-test" });

    session.sendMessage("Hello");
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "persist-test", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);

    expect(lines.length).toBeGreaterThanOrEqual(1);
    const userMsg = JSON.parse(lines[0]);
    expect(userMsg.role).toBe("user");
    expect(userMsg.content).toBe("Hello");
    expect(userMsg.sessionId).toBe("persist-test");
    expect(session.metadata.assistantMessageCount).toBe(0);
  });

  it("persists assistant message on done", async () => {
    const session = createSession({ sessionId: "persist-asst" });

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Hello back!"));
    mockProc._stdout.push(resultLine("claude-s1"));
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "persist-asst", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);

    expect(lines.length).toBe(2); // user + assistant
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.role).toBe("assistant");
    expect(assistantMsg.content).toBe("Hello back!");
  });

  it("advances updatedAt for a tool-only turn without counting an assistant message", async () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(new Date("2026-02-11T00:00:00.000Z"));
    const session = createSession({ sessionId: "tool-only-updatedat" });

    session.sendMessage("Run a tool");
    // Captured synchronously: sendMessage() bumps updatedAt in-memory before
    // the turn ever streams anything, so this is the pre-turn-completion value.
    const beforeUpdatedAt = session.metadata.updatedAt;

    vi.setSystemTime(new Date("2026-02-11T00:00:01.000Z"));

    mockProc._stdout.push(
      assistantToolUseLine({ id: "toolu_only", name: "Bash", input: { command: "pwd" } }),
    );
    mockProc._stdout.push(userLine([{ tool_use_id: "toolu_only", content: "/tmp/test" }]));
    mockProc._stdout.push(resultLine("tool-only-session"));
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "tool-only-updatedat", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);

    expect(lines.length).toBe(2); // user + assistant (tool call only, no text)
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.role).toBe("assistant");
    expect(assistantMsg.content).toBe("");
    expect(assistantMsg.toolCalls?.[0]?.name).toBe("Bash");
    expect(session.metadata.assistantMessageCount).toBe(0);

    const metaPath = join(tempDir, "sessions", "tool-only-updatedat", "metadata.json");
    const persistedMeta = JSON.parse(await readFile(metaPath, "utf-8"));
    expect(new Date(persistedMeta.updatedAt).getTime()).toBeGreaterThan(
      new Date(beforeUpdatedAt).getTime(),
    );
  });

  it("advances updatedAt for a turn that persists no assistant message at all", async () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(new Date("2026-02-11T00:00:00.000Z"));
    const session = createSession({ sessionId: "no-output-updatedat" });

    session.sendMessage("Say nothing");
    const beforeUpdatedAt = session.metadata.updatedAt;

    vi.setSystemTime(new Date("2026-02-11T00:00:01.000Z"));

    // Runner exits cleanly with no text, tool calls, activities, or reasoning
    // and no cancellation is surfaced (clean exit code).
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "no-output-updatedat", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);

    expect(lines.length).toBe(1); // only the user message, no assistant message appended
    expect(session.metadata.assistantMessageCount).toBe(0);

    const metaPath = join(tempDir, "sessions", "no-output-updatedat", "metadata.json");
    const persistedMeta = JSON.parse(await readFile(metaPath, "utf-8"));
    expect(new Date(persistedMeta.updatedAt).getTime()).toBeGreaterThan(
      new Date(beforeUpdatedAt).getTime(),
    );
  });

  it("saves metadata with pre-generated claudeSessionId", async () => {
    const session = createSession({ sessionId: "meta-test" });

    session.sendMessage("Hi");

    // Capture the pre-generated session ID
    const args = mockSpawn.mock.calls[0][1] as string[];
    const preGeneratedId = args[args.indexOf("--session-id") + 1];

    mockProc._stdout.push(assistantLine("Hello"));
    mockProc._stdout.push(resultLine(preGeneratedId));
    mockProc._emitClose(0);

    await session.drain();

    const metaPath = join(tempDir, "sessions", "meta-test", "metadata.json");
    const raw = await readFile(metaPath, "utf-8");
    const meta = JSON.parse(raw);

    expect(meta.sessionId).toBe("meta-test");
    expect(meta.claudeSessionId).toBe(preGeneratedId);
    expect(meta.assistantMessageCount).toBe(1);
    expect(meta.readAssistantMessageCount).toBe(0);
  });

  it("getMessages() returns persisted messages", async () => {
    const session = createSession({ sessionId: "getmsgs-test" });

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Hey!"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const messages = await session.getMessages();
    expect(messages).toHaveLength(2);
    expect(messages[0].role).toBe("user");
    expect(messages[1].role).toBe("assistant");
  });

  it("getMessages() returns empty for fresh session", async () => {
    const session = createSession();
    const messages = await session.getMessages();
    expect(messages).toEqual([]);
  });

  it("getMessages() skips corrupted JSONL lines", async () => {
    const fs = await import("node:fs/promises");
    const sessionId = "corrupt-line-test";
    const session = createSession({ sessionId });

    // Write a valid message
    session.sendMessage("Hello");
    mockProc._stdout.push(assistantLine("World"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);
    await session.drain();

    // Manually inject a corrupted line into the JSONL file
    const messagesPath = join(tempDir, "sessions", sessionId, "messages.jsonl");
    await fs.appendFile(messagesPath, "THIS IS NOT JSON\n", "utf-8");

    // Write another valid message via a fresh session
    const session2 = await ConversationSession.load({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId,
    });
    const messages = await session2.getMessages();
    // Should have the 2 valid messages, skipping the corrupted line
    expect(messages).toHaveLength(2);
    expect(messages[0].role).toBe("user");
    expect(messages[1].role).toBe("assistant");
  });

  it("appendMessage recovers from interrupted write (missing trailing newline)", async () => {
    const fs = await import("node:fs/promises");
    const sessionId = "interrupted-write-test";
    const session = createSession({ sessionId });

    // Write a first message normally
    session.sendMessage("First");
    mockProc._stdout.push(assistantLine("Reply"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);
    await session.drain();

    // Simulate an interrupted write: append truncated JSON without trailing newline
    const messagesPath = join(tempDir, "sessions", sessionId, "messages.jsonl");
    await fs.appendFile(messagesPath, '{"id":"broken","role":"assistant","content":"trunc', "utf-8");

    // Load a fresh session and send a new message — it should not be concatenated
    mockProc = createMockProcess();
    mockSpawn.mockReturnValue(mockProc);
    const session2 = await ConversationSession.load({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId,
    });
    session2.sendMessage("Second");
    mockProc._stdout.push(assistantLine("Reply2"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);
    await session2.drain();

    const messages = await session2.getMessages();
    // 2 from first turn + corrupted line skipped + 2 from second turn = 4
    expect(messages).toHaveLength(4);
    expect(messages[0].role).toBe("user");
    expect(messages[0].content).toBe("First");
    expect(messages[2].role).toBe("user");
    expect(messages[2].content).toBe("Second");
    expect(messages[3].role).toBe("assistant");
  });

  it("static load() restores metadata from disk", async () => {
    // First session creates metadata
    const session1 = createSession({ sessionId: "load-test" });
    session1.sendMessage("Hi");

    // Capture the pre-generated session ID
    const args = mockSpawn.mock.calls[0][1] as string[];
    const preGeneratedId = args[args.indexOf("--session-id") + 1];

    mockProc._stdout.push(assistantLine("Hey"));
    mockProc._stdout.push(resultLine(preGeneratedId));
    mockProc._emitClose(0);
    await session1.drain();

    // Load from disk
    const session2 = await ConversationSession.load({
      cwd: "/tmp/test",
      dataDir: tempDir,
      workspaceId: "ws-test",
      sessionId: "load-test",
    });

    expect(session2.metadata.claudeSessionId).toBe(preGeneratedId);
    expect(session2.metadata.assistantMessageCount).toBe(1);
    expect(session2.metadata.readAssistantMessageCount).toBe(0);
  });

  it("kills blocking AskUserQuestion tool calls and emits tool_input_required", async () => {
    const session = createSession({ sessionId: "tool-input-required" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Need your input");
    mockProc._stdout.push(
      assistantLine("I need info", {
        id: "toolu_ask",
        name: "AskUserQuestion",
        input: { questions: [{ question: "Choose", options: [{ label: "A" }] }] },
      }),
    );

    expect(mockProc.kill).toHaveBeenCalledWith("SIGKILL");

    mockProc._emitClose(137);
    await waitForMessages(messages, "tool_input_required");

    const doneEvents = messages.filter((m) => m.type === "done");
    const cancelledEvents = messages.filter((m) => m.type === "cancelled");
    const requiredEvents = messages.filter((m) => m.type === "tool_input_required");

    expect(doneEvents).toHaveLength(1);
    expect(cancelledEvents).toHaveLength(0);
    expect(requiredEvents).toHaveLength(1);
    expect(requiredEvents[0]).toMatchObject({
      type: "tool_input_required",
      sessionId: "tool-input-required",
      toolName: "AskUserQuestion",
      toolUseId: "toolu_ask",
      input: { questions: [{ question: "Choose", options: [{ label: "A" }] }] },
    });
    expect(session.status).toBe("idle");
  });

  it("falls back to empty object when blocking tool input is invalid JSON", async () => {
    const session = createSession({ sessionId: "tool-input-invalid" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Need your input");
    mockProc._stdout.push(
      assistantLine("Broken input", {
        id: "toolu_ask",
        name: "AskUserQuestion",
        input: "{bad-json",
      }),
    );

    mockProc._emitClose(137);
    await session.drain();

    const required = messages.find((m) => m.type === "tool_input_required");
    expect(required).toBeDefined();
    if (required?.type === "tool_input_required") {
      expect(required.input).toEqual({});
    }
  });

  it("formats AskUserQuestion answers with question and option labels", () => {
    const session = createSession({ sessionId: "respond-format" });
    const sendSpy = vi.spyOn(session, "sendMessage").mockImplementation(() => {});

    session.respondToToolInput("AskUserQuestion", {
      type: "answer",
      questions: [
        {
          question: "Preferred language?",
          options: [{ label: "TypeScript" }, { label: "Rust" }],
        },
        {
          question: "Why?",
          options: [],
        },
      ],
      answers: [
        { questionIndex: 0, selectedOptions: [1] },
        { questionIndex: 1, selectedOptions: [], customText: "Performance and safety" },
      ],
    });

    expect(sendSpy).toHaveBeenCalledWith(
      "Here are my answers to your questions:\n\"Preferred language?\" → Rust\n\"Why?\" → \"Performance and safety\"",
    );
  });

  it("falls back to numbered labels when question metadata is missing", () => {
    const session = createSession({ sessionId: "respond-fallback" });
    const sendSpy = vi.spyOn(session, "sendMessage").mockImplementation(() => {});

    session.respondToToolInput("AskUserQuestion", {
      type: "answer",
      answers: [{ questionIndex: 2, selectedOptions: [4] }],
    });

    expect(sendSpy).toHaveBeenCalledWith(
      "Here are my answers to your questions:\nQuestion 3 → Option 5",
    );
  });

  it("maps approve and reject tool responses to follow-up messages", () => {
    const session = createSession({ sessionId: "respond-actions" });
    const sendSpy = vi.spyOn(session, "sendMessage").mockImplementation(() => {});

    session.respondToToolInput("ExitPlanMode", { type: "approve" });
    session.respondToToolInput("AskUserQuestion", { type: "reject", message: "Not this option" });
    session.respondToToolInput("AskUserQuestion", { type: "reject" });

    expect(sendSpy).toHaveBeenNthCalledWith(
      1,
      "Plan approved. Proceed with implementation.",
      { planMode: false },
      undefined,
      expect.stringContaining("ExitPlanMode (unknown)"),
    );
    expect(sendSpy).toHaveBeenNthCalledWith(2, "Not this option");
    expect(sendSpy).toHaveBeenNthCalledWith(
      3,
      "I reject this. Please suggest an alternative approach.",
    );
  });

  it("includes the last blocking tool id when approving ExitPlanMode", () => {
    const session = createSession({ sessionId: "respond-approve-tool-id" });

    session.sendMessage("Plan this");
    mockProc._stdout.push(
      assistantToolUseLine({ id: "toolu_plan_42", name: "ExitPlanMode", input: { planFile: "plan.md" } }),
    );

    const sendSpy = vi.spyOn(session, "sendMessage").mockImplementation(() => {});
    session.respondToToolInput("ExitPlanMode", { type: "approve" });

    expect(sendSpy).toHaveBeenCalledWith(
      "Plan approved. Proceed with implementation.",
      { planMode: false },
      undefined,
      expect.stringContaining("ExitPlanMode (toolu_plan_42)"),
    );
  });

  it("sends 'Question dismissed.' for AskUserQuestion reject with [question_dismissed] marker", () => {
    const session = createSession({ sessionId: "ask-dismiss" });
    const sendSpy = vi.spyOn(session, "sendMessage").mockImplementation(() => {});

    session.respondToToolInput("AskUserQuestion", { type: "reject", message: "[question_dismissed]" });

    expect(sendSpy).toHaveBeenCalledTimes(1);
    expect(sendSpy).toHaveBeenCalledWith("Question dismissed.");
  });

  // ── Image attachment tests ──────────────────────────────────────────

  it("emits user_message with URL-based images after saving to disk", async () => {
    const session = createSession({ sessionId: "img-user-msg" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    const pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const images = [
      { name: "screenshot.png", mediaType: "image/png", dataUrl: `data:image/png;base64,${pngBase64}` },
    ];
    session.sendMessage("Analyze this", undefined, images);

    const userEvents = await waitForMessages(messages, "user_message");
    expect(userEvents).toHaveLength(1);
    if (userEvents[0].type === "user_message") {
      expect(userEvents[0].message.content).toBe("Analyze this");
      expect(userEvents[0].message.images).toHaveLength(1);
      // dataUrl should be an API path, not the original base64 (resized to .jpg)
      expect(userEvents[0].message.images![0].dataUrl).toMatch(
        /^\/api\/workspaces\/ws-test\/sessions\/img-user-msg\/attachments\/.+\.jpg$/,
      );
      expect(userEvents[0].message.images![0].name).toBe("screenshot.png");
      expect(userEvents[0].message.images![0].mediaType).toBe("image/png");
    }
  });

  it("correlates an attachment failure that happens before the user-message echo", async () => {
    const sessionId = "img-save-failure";
    const sessionDir = join(tempDir, "sessions", sessionId);
    await mkdir(sessionDir, { recursive: true });
    await writeFile(join(sessionDir, "attachments"), "not a directory");

    const session = createSession({ sessionId });
    const messages: WsOutgoing[] = [];
    const errors: Array<{ error: Error; clientMessageId?: string }> = [];
    session.on("message", (message) => messages.push(message));
    session.on("error", (error: Error, clientMessageId?: string) => {
      errors.push({ error, clientMessageId });
    });

    session.sendMessage(
      "Analyze this",
      undefined,
      [{ name: "shot.png", mediaType: "image/png", dataUrl: "data:image/png;base64,AAAA" }],
      undefined,
      undefined,
      "local-image-failure",
    );

    await waitForCondition(() => errors.some((entry) => entry.clientMessageId === "local-image-failure"));

    expect(errors.find((entry) => entry.clientMessageId === "local-image-failure")?.error).toBeInstanceOf(Error);
    expect(messages.some((message) => message.type === "user_message")).toBe(false);
  });

  it("does not include images field when no images are provided", () => {
    const session = createSession({ sessionId: "no-img" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hello");

    const userEvents = messages.filter((m) => m.type === "user_message");
    expect(userEvents).toHaveLength(1);
    if (userEvents[0].type === "user_message") {
      expect(userEvents[0].message.images).toBeUndefined();
    }
  });

  it("does not include images field when images array is empty", () => {
    const session = createSession({ sessionId: "empty-img" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hello", undefined, []);

    const userEvents = messages.filter((m) => m.type === "user_message");
    expect(userEvents).toHaveLength(1);
    if (userEvents[0].type === "user_message") {
      expect(userEvents[0].message.images).toBeUndefined();
    }
  });

  it("saves images to disk and builds augmented prompt", async () => {
    const session = createSession({ sessionId: "img-save" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    // Small valid base64 PNG pixel
    const pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const images = [
      { name: "pixel.png", mediaType: "image/png", dataUrl: `data:image/png;base64,${pngBase64}` },
    ];

    session.sendMessage("Look at this", undefined, images);

    await waitForCondition(() => mockSpawn.mock.calls.length === 1);

    expect(mockSpawn).toHaveBeenCalledTimes(1);
    const args = mockSpawn.mock.calls[0][1] as string[];
    const promptArg = args[args.length - 1];
    expect(promptArg).toContain("Look at this");
    expect(promptArg).toContain("image(s)");
    expect(promptArg).toContain("Read tool");
    expect(promptArg).toContain(".jpg");
  });

  it("sends Codex app-server images as native localImage inputs", async () => {
    const session = createSession({ sessionId: "codex-img-native" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    const pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const images = [
      { name: "pixel.png", mediaType: "image/png", dataUrl: `data:image/png;base64,${pngBase64}` },
    ];

    session.sendMessage("Look at this", { model: "codex:gpt-5.5" }, images);

    const init = await waitForStdinMethod(mockProc, "initialize");
    mockProc._stdout.push(appServerResponse(init.id, {
      userAgent: "codex-test",
      codexHome: "/tmp/codex",
      platformFamily: "unix",
      platformOs: "linux",
    }));

    const threadStart = await waitForStdinMethod(mockProc, "thread/start");
    mockProc._stdout.push(appServerResponse(threadStart.id, {
      thread: { id: "thread-codex-img" },
    }));

    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    const params = turnStart.params as { input?: Array<Record<string, unknown>> };
    expect(params.input).toHaveLength(2);
    expect(params.input?.[0]).toEqual({ type: "text", text: "Look at this", text_elements: [] });
    expect(params.input?.[0]?.text).not.toContain("Read tool");
    expect(params.input?.[1]).toMatchObject({
      type: "localImage",
      path: expect.stringMatching(/codex-img-native\/attachments\/.+\.jpg$/),
    });

    mockProc._stdout.push(appServerResponse(turnStart.id, {
      turn: { id: "turn-codex-img" },
    }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-codex-img",
      turn: { id: "turn-codex-img", durationMs: 5, status: "completed" },
    }));
    await waitForMessages(messages, "done");
  });

  it("uses fallback prompt when images are sent without text", async () => {
    const session = createSession({ sessionId: "img-no-text" });

    const pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const images = [
      { name: "pixel.png", mediaType: "image/png", dataUrl: `data:image/png;base64,${pngBase64}` },
    ];

    session.sendMessage("", undefined, images);
    await waitForCondition(() => mockSpawn.mock.calls.length === 1);

    expect(mockSpawn).toHaveBeenCalledTimes(1);
    const args = mockSpawn.mock.calls[0][1] as string[];
    const promptArg = args[args.length - 1];
    expect(promptArg).toContain("Please analyze the attached image(s)");
    expect(promptArg).toContain("Read tool");
  });

  it("skips images with invalid data URL format", async () => {
    const session = createSession({ sessionId: "img-invalid" });

    const images = [
      { name: "bad.png", mediaType: "image/png", dataUrl: "not-a-data-url" },
    ];

    session.sendMessage("Check this", undefined, images);
    await waitForCondition(() => mockSpawn.mock.calls.length === 1);

    // spawnCli still called but no file paths in the prompt since image was skipped
    expect(mockSpawn).toHaveBeenCalledTimes(1);
    const args = mockSpawn.mock.calls[0][1] as string[];
    const promptArg = args[args.length - 1];
    // The prompt should still indicate 0 images were attached effectively
    expect(promptArg).toContain("0 image(s)");
  });

  it("extracts file extension from mediaType", async () => {
    const session = createSession({ sessionId: "img-ext" });
    const { readdir } = await import("node:fs/promises");

    // Valid 1x1 JPEG (sharp can process this → outputs .jpg)
    const pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const images = [
      { name: "photo.jpg", mediaType: "image/jpeg", dataUrl: `data:image/jpeg;base64,${pngBase64}` },
    ];

    session.sendMessage("Photo", undefined, images);
    await waitForCondition(() => mockSpawn.mock.calls.length === 1);

    const attachmentsDir = join(tempDir, "sessions", "img-ext", "attachments");
    const files = await readdir(attachmentsDir);
    expect(files).toHaveLength(1);
    expect(files[0]).toMatch(/\.jpg$/);
  });

  it("creates attachments directory for multiple images", async () => {
    const session = createSession({ sessionId: "img-multi" });
    const { readdir } = await import("node:fs/promises");

    const base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const images = [
      { name: "a.png", mediaType: "image/png", dataUrl: `data:image/png;base64,${base64}` },
      { name: "b.png", mediaType: "image/png", dataUrl: `data:image/png;base64,${base64}` },
    ];

    session.sendMessage("Two images", undefined, images);
    await waitForCondition(() => mockSpawn.mock.calls.length === 1);

    const attachmentsDir = join(tempDir, "sessions", "img-multi", "attachments");
    const files = await readdir(attachmentsDir);
    expect(files).toHaveLength(2);
  });

  it("persists user message with API URL paths instead of base64", async () => {
    const session = createSession({ sessionId: "img-persist" });

    const pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const images = [
      { name: "test.png", mediaType: "image/png", dataUrl: `data:image/png;base64,${pngBase64}` },
    ];

    session.sendMessage("With image", undefined, images);
    await waitForCondition(() => mockSpawn.mock.calls.length === 1);
    mockProc._emitClose(0);
    await session.drain();

    const messagesPath = join(tempDir, "sessions", "img-persist", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    expect(lines.length).toBeGreaterThanOrEqual(1);
    const userMsg = JSON.parse(lines[0]);
    expect(userMsg.role).toBe("user");
    expect(userMsg.content).toBe("With image");
    expect(userMsg.images).toHaveLength(1);
    expect(userMsg.images[0].name).toBe("test.png");
    expect(userMsg.images[0].mediaType).toBe("image/png");
    // dataUrl should be an API path, not base64
    expect(userMsg.images[0].dataUrl).toMatch(/^\/api\/workspaces\//);
    expect(userMsg.images[0].dataUrl).not.toContain("base64");
  });

  it("emitted image URL matches the saved attachment filename on disk", async () => {
    const session = createSession({ sessionId: "img-url-match" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));
    const { readdir } = await import("node:fs/promises");

    const pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    const images = [
      { name: "pixel.png", mediaType: "image/png", dataUrl: `data:image/png;base64,${pngBase64}` },
    ];

    session.sendMessage("Match test", undefined, images);
    await waitForMessages(messages, "user_message");

    const attachmentsDir = join(tempDir, "sessions", "img-url-match", "attachments");
    const files = await readdir(attachmentsDir);
    expect(files).toHaveLength(1);

    const userEvents = messages.filter((m) => m.type === "user_message");
    if (userEvents[0].type === "user_message") {
      // The URL should end with the same filename that's on disk
      expect(userEvents[0].message.images![0].dataUrl).toContain(files[0]);
    }
  });

  it("persists durationMs from result event in assistant message", async () => {
    const session = createSession({ sessionId: "duration-persist" });

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Reply"));
    mockProc._stdout.push(
      JSON.stringify({ type: "result", session_id: "s1", duration_ms: 2500 }) + "\n",
    );
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "duration-persist", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    expect(lines.length).toBe(2);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.durationMs).toBe(2500);
  });

  it("persists fallback durationMs when result event omits duration", async () => {
    const session = createSession({ sessionId: "duration-fallback" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Reply"));
    mockProc._stdout.push(resultLine("s1"));
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "duration-fallback", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    expect(lines.length).toBe(2);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.durationMs).toEqual(expect.any(Number));

    const done = messages.find((msg) => msg.type === "done");
    expect(done).toMatchObject({ type: "done", durationMs: expect.any(Number) });
  });

  it("persists thinking content in assistant message", async () => {
    const session = createSession({ sessionId: "thinking-persist" });

    session.sendMessage("Think");
    mockProc._stdout.push(thinkingAssistantLine("Deep thought", "The answer"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "thinking-persist", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.reasoningSegments).toEqual([{
      id: "reasoning:msg-1:0:0",
      body: "Deep thought",
    }]);
    expect(assistantMsg.reasoningBlocks).toEqual([{
      id: "reasoning:msg-1:0",
      text: "Deep thought",
    }]);
    expect(assistantMsg.content).toBe("The answer");
  });

  it("persists multiple reasoning segments parsed into thoughts", async () => {
    const session = createSession({ sessionId: "reasoning-segments-persist" });

    session.sendMessage("Think in phases");
    mockProc._stdout.push(reasoningAssistantLine("reasoning-1", [
      { type: "thinking", thinking: "First " },
      { type: "redacted_thinking", data: "encrypted" },
    ]));
    mockProc._stdout.push(reasoningAssistantLine("reasoning-1", [
      { type: "thinking", thinking: "phase" },
    ]));
    mockProc._stdout.push(reasoningAssistantLine("reasoning-2", [
      { type: "thinking", thinking: "Second phase" },
    ]));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "reasoning-segments-persist", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.reasoningSegments).toEqual([
      { id: "reasoning:reasoning-1:0:0", body: "First phase" },
      { id: "reasoning:reasoning-2:0:0", body: "Second phase" },
    ]);
  });

  it("strips Codex summary part separators from persisted reasoning", async () => {
    const session = createSession({ sessionId: "reasoning-separator-strip" });

    session.sendMessage("Think");
    mockProc._stdout.push(reasoningAssistantLine("reasoning-1", [
      { type: "thinking", thinking: "**First part**" },
    ]));
    // Codex streams the `<!-- -->` part separator token-split across deltas,
    // so it can only be removed from accumulated content at finalize time.
    mockProc._stdout.push(reasoningAssistantLine("reasoning-1", [
      { type: "thinking", thinking: "\n\n<!--" },
    ]));
    mockProc._stdout.push(reasoningAssistantLine("reasoning-1", [
      { type: "thinking", thinking: " -->\n\n" },
    ]));
    mockProc._stdout.push(reasoningAssistantLine("reasoning-1", [
      { type: "thinking", thinking: "Second part" },
    ]));
    mockProc._stdout.push(reasoningAssistantLine("reasoning-2", [
      { type: "thinking", thinking: "**Headline only**\n\n<!-- -->" },
    ]));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "reasoning-separator-strip", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.reasoningSegments).toEqual([
      { id: "reasoning:reasoning-1:0:0", headline: "First part", body: "Second part" },
      { id: "reasoning:reasoning-2:0:0", headline: "Headline only" },
    ]);
    // The raw block text is persisted losslessly, separators included.
    expect(assistantMsg.reasoningBlocks).toEqual([
      { id: "reasoning:reasoning-1:0", text: "**First part**\n\n<!-- -->\n\nSecond part" },
      { id: "reasoning:reasoning-2:0", text: "**Headline only**\n\n<!-- -->" },
    ]);
  });

  it("persists tool calls in assistant message", async () => {
    const session = createSession({ sessionId: "toolcall-persist" });

    session.sendMessage("Do something");
    mockProc._stdout.push(
      assistantLine("Let me read.", { id: "toolu_1", name: "Read", input: { file_path: "/a" } }),
    );
    mockProc._stdout.push(userLine([{ tool_use_id: "toolu_1", content: "file data" }]));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "toolcall-persist", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.toolCalls).toHaveLength(1);
    expect(assistantMsg.toolCalls[0].name).toBe("Read");
    expect(assistantMsg.toolCalls[0].output).toBe("file data");
  });

  it("kills blocking ExitPlanMode tool and emits tool_input_required", async () => {
    const session = createSession({ sessionId: "exit-plan-block" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Plan this");
    mockProc._stdout.push(
      assistantToolUseLine({ id: "toolu_plan", name: "ExitPlanMode", input: { planFile: "plan.md" } }),
    );

    expect(mockProc.kill).toHaveBeenCalledWith("SIGKILL");

    mockProc._emitClose(137);
    await session.drain();

    const requiredEvents = messages.filter((m) => m.type === "tool_input_required");
    expect(requiredEvents).toHaveLength(1);
    expect(requiredEvents[0]).toMatchObject({
      type: "tool_input_required",
      sessionId: "exit-plan-block",
      toolName: "ExitPlanMode",
      toolUseId: "toolu_plan",
    });
    expect(session.status).toBe("idle");
  });

  it("emits plan_mode_changed for EnterPlanMode and ExitPlanMode tool use blocks", async () => {
    const session = createSession({ sessionId: "plan-mode-events" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Plan this");
    mockProc._stdout.push(
      assistantToolUseLine({ id: "toolu_enter", name: "EnterPlanMode", input: {} }),
    );
    mockProc._stdout.push(
      assistantToolUseLine({ id: "toolu_exit", name: "ExitPlanMode", input: { plan: "Step 1" } }),
    );

    mockProc._emitClose(137);
    await session.drain();

    const planModeEvents = messages.filter((m) => m.type === "plan_mode_changed");
    expect(planModeEvents).toMatchObject([
      { type: "plan_mode_changed", sessionId: "plan-mode-events", active: true },
      { type: "plan_mode_changed", sessionId: "plan-mode-events", active: false },
    ]);
  });

  // ── Conversation title tests ──────────────────────────────────────

  it("sets title from first user message", () => {
    const session = createSession({ sessionId: "title-set" });
    session.sendMessage("Fix the login bug");
    expect(session.metadata.title).toBe("Fix the login bug");
  });

  it("truncates title at 50 characters with ellipsis", () => {
    const session = createSession({ sessionId: "title-truncate" });
    const longMsg = "This is a very long message that definitely exceeds the fifty character limit by a lot";
    session.sendMessage(longMsg);
    expect(session.metadata.title).toBe("This is a very long message that definitely exc...");
    expect(session.metadata.title!.length).toBeLessThanOrEqual(50);
  });

  it("uses only the first line for title on multiline messages", () => {
    const session = createSession({ sessionId: "title-multiline" });
    session.sendMessage("First line\nSecond line\nThird line");
    expect(session.metadata.title).toBe("First line");
  });

  it("does not overwrite title on subsequent messages", () => {
    const session = createSession({ sessionId: "title-keep" });
    session.sendMessage("Original title");

    mockProc._stdout.push(assistantLine("OK"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    const mockProc2 = createMockProcess();
    mockSpawn.mockReturnValue(mockProc2);

    session.sendMessage("Second message");
    expect(session.metadata.title).toBe("Original title");
  });

  it("persists title in metadata.json", async () => {
    const session = createSession({ sessionId: "title-persist" });
    session.sendMessage("Persist this title");

    mockProc._stdout.push(assistantLine("Done"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const metaPath = join(tempDir, "sessions", "title-persist", "metadata.json");
    const raw = await readFile(metaPath, "utf-8");
    const meta = JSON.parse(raw);
    expect(meta.title).toBe("Persist this title");
  });

  it("trims whitespace before setting title", () => {
    const session = createSession({ sessionId: "title-trim" });
    session.sendMessage("  padded message  \n  more lines  ");
    expect(session.metadata.title).toBe("padded message");
  });

  it("emits first_message event on first sendMessage", () => {
    const session = createSession({ sessionId: "first-msg-evt" });
    const firstMessages: string[] = [];
    session.on("first_message", (content) => firstMessages.push(content));

    session.sendMessage("Hello world");
    expect(firstMessages).toEqual(["Hello world"]);
  });

  it("does not emit first_message on second sendMessage", () => {
    const session = createSession({ sessionId: "no-second-evt" });
    const firstMessages: string[] = [];
    session.on("first_message", (content) => firstMessages.push(content));

    session.sendMessage("First");
    mockProc._stdout.push(assistantLine("OK"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    const mockProc2 = createMockProcess();
    mockSpawn.mockReturnValue(mockProc2);

    session.sendMessage("Second");
    expect(firstMessages).toEqual(["First"]);
  });

  it("setTitle() updates metadata title", async () => {
    const session = createSession({ sessionId: "set-title" });
    session.sendMessage("Initial message");

    // Naive title should be set
    expect(session.metadata.title).toBe("Initial message");

    // Override with setTitle
    session.setTitle("AI-generated title");
    expect(session.metadata.title).toBe("AI-generated title");

    // Wait for persistence
    mockProc._emitClose(0);
    await session.drain();

    const metaPath = join(tempDir, "sessions", "set-title", "metadata.json");
    const raw = await readFile(metaPath, "utf-8");
    const meta = JSON.parse(raw);
    expect(meta.title).toBe("AI-generated title");
  });

  it("SIGKILL timeout fires after SIGTERM on stop()", async () => {
    vi.useFakeTimers();
    const session = createSession();
    session.sendMessage("Hi");

    // Override kill to not actually close the process
    mockProc.kill.mockReturnValue(true);
    session.stop();

    expect(mockProc.kill).toHaveBeenCalledWith("SIGTERM");

    vi.advanceTimersByTime(5000);

    // After 5s, SIGKILL should be attempted
    expect(mockProc.kill).toHaveBeenCalledWith("SIGKILL");

    vi.useRealTimers();
  });

  it("drain waits for a streaming turn to exit before resolving", async () => {
    const session = createSession({ sessionId: "drain-waits" });
    session.sendMessage("Hello");

    let resolved = false;
    const drainPromise = session.drain().then(() => {
      resolved = true;
    });

    await Promise.resolve();
    expect(resolved).toBe(false);

    mockProc._stdout.push(assistantLine("Done"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await drainPromise;
    expect(resolved).toBe(true);
    expect(session.status).toBe("idle");
  });

  // ── Provider locking tests ───────────────────────────────────────

  it("locks provider on first sendMessage based on model prefix", () => {
    const session = createSession({ sessionId: "lock-test" });

    // Retired gpt-5.3-codex aliases to gpt-6.2-sol in the canonical run options.
    session.sendMessage("Hello", { model: "codex:gpt-5.3-codex", thinkingLevel: "low" });
    expect(session.metadata.lockedProvider).toBe("codex");
    expect(session.metadata.lastRunOptions).toEqual({
      model: "codex:gpt-6.2-sol",
      planMode: false,
      thinkingLevel: "low",
      fastMode: false,
      outputStyle: "default",
    });
  });

  it("normalizes K3 effort to high by default and preserves supported selections", () => {
    const defaultSession = createSession({ sessionId: "lock-kimi-default" });
    defaultSession.sendMessage("Hello", { model: "kimi:k3" });
    expect(defaultSession.metadata.lastRunOptions?.thinkingLevel).toBe("high");

    const selectedSession = createSession({ sessionId: "lock-kimi-selected" });
    selectedSession.sendMessage("Hello", { model: "kimi:k3", thinkingLevel: "low" });
    expect(selectedSession.metadata.lastRunOptions?.thinkingLevel).toBe("low");
  });

  it("defaults to claude provider when model has no prefix", () => {
    const session = createSession({ sessionId: "lock-default" });

    session.sendMessage("Hello", { model: "fable-5-1", thinkingLevel: "low", fastMode: true });
    expect(session.metadata.lockedProvider).toBe("claude");
    expect(session.metadata.lastRunOptions).toEqual({
      model: "claude:fable-5-2",
      planMode: false,
      thinkingLevel: "low",
      fastMode: true,
      outputStyle: "default",
    });
  });

  it("defaults, persists, and locks Claude output style for the conversation", () => {
    const session = createSession({ sessionId: "lock-output-style" });

    session.sendMessage("First", { model: "claude:opus-5-6", outputStyle: "explanatory" });
    expect(session.metadata.lastRunOptions?.outputStyle).toBe("explanatory");

    mockProc._stdout.push(assistantLine("OK"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    const mockProc2 = createMockProcess();
    mockSpawn.mockReturnValue(mockProc2);

    expect(() => session.sendMessage("Second", { model: "claude:sonnet-5" })).not.toThrow();
    expect(session.metadata.lastRunOptions?.outputStyle).toBe("explanatory");
  });

  it("rejects changing Claude output style after the first user message", () => {
    const session = createSession({ sessionId: "reject-output-style-change" });

    session.sendMessage("First", { model: "claude:opus-5-6", outputStyle: "learning" });
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    expect(() => session.sendMessage("Second", {
      model: "claude:opus-5-6",
      outputStyle: "concise",
    })).toThrow('Output style mismatch: session locked to "learning"');
  });

  it("uses Default output style when Claude clients omit a selection", () => {
    const session = createSession({ sessionId: "default-output-style" });

    session.sendMessage("Hello", { model: "claude:sonnet-5" });

    expect(session.metadata.lastRunOptions?.outputStyle).toBe("default");
  });

  it("does not apply output styles to automation sessions", () => {
    const session = createSession({
      sessionId: "automation-output-style",
      sessionKind: "automation",
    });

    session.sendMessage("Hello", { model: "claude:sonnet-5" });

    expect(session.metadata.lastRunOptions?.outputStyle).toBeUndefined();
    const args = mockSpawn.mock.calls[0]?.[1] as string[];
    expect(args).not.toContain("--settings");
  });

  it("rejects Codex personalities on models that do not support them", () => {
    const session = createSession({ sessionId: "reject-unsupported-codex-personality" });

    expect(() => session.sendMessage("Hello", {
      model: "codex:gpt-6.3-astra",
      outputStyle: "friendly",
    })).toThrow('Output style "friendly" is not supported by model "codex:gpt-6.3-astra"');
  });

  it("rejects switching a locked Codex personality to an unsupported model", async () => {
    const session = createSession({ sessionId: "reject-locked-codex-personality-model" });
    const messages: WsOutgoing[] = [];
    session.on("message", (message) => messages.push(message));

    session.sendMessage("First", { model: "codex:gpt-6.2-sol", outputStyle: "pragmatic" });
    await completeAppServerTurn(mockProc, "thread-codex-style", "turn-codex-style");
    await waitForMessages(messages, "done");

    expect(() => session.sendMessage("Second", { model: "codex:gpt-6-luna" }))
      .toThrow('Output style "pragmatic" is not supported by model "codex:gpt-6-luna"');
  });

  it("allows the native Codex default across models and omits personality", async () => {
    const session = createSession({ sessionId: "codex-default-model-switch" });
    const messages: WsOutgoing[] = [];
    session.on("message", (message) => messages.push(message));

    session.sendMessage("First", { model: "codex:gpt-6.2-sol", outputStyle: "default" });
    await respondToAppServerThreadStart(mockProc, "thread-codex-default");
    expect(getStdinMethod(mockProc, "thread/start").params).not.toHaveProperty("personality");
    const turnStart = await waitForStdinMethod(mockProc, "turn/start");
    mockProc._stdout.push(appServerResponse(turnStart.id, { turn: { id: "turn-codex-default" } }));
    mockProc._stdout.push(appServerNotification("turn/completed", {
      threadId: "thread-codex-default",
      turn: { id: "turn-codex-default", status: "completed" },
    }));
    await waitForMessages(messages, "done");

    expect(() => session.sendMessage("Second", { model: "codex:gpt-6.3-astra" })).not.toThrow();
    expect(session.metadata.lastRunOptions?.outputStyle).toBe("default");
  });

  it("settles on Default when switching from unsupported Codex to gpt-6.2-sol", async () => {
    const session = createSession({ sessionId: "codex-add-default-after-switch" });
    const messages: WsOutgoing[] = [];
    session.on("message", (message) => messages.push(message));

    session.sendMessage("First", { model: "codex:gpt-6.3-astra" });
    await completeAppServerTurn(mockProc, "thread-codex-unsupported", "turn-codex-unsupported");
    await waitForMessages(messages, "done");

    expect(() => session.sendMessage("Second", {
      model: "codex:gpt-6.2-sol",
      outputStyle: "default",
    })).not.toThrow();
    expect(session.metadata.lastRunOptions?.outputStyle).toBe("default");
  });

  it("defaults to claude provider when no model specified", () => {
    const session = createSession({ sessionId: "lock-no-model" });

    session.sendMessage("Hello");
    expect(session.metadata.lockedProvider).toBe("claude");
  });

  it("resolves provider once per sendMessage call", () => {
    const resolveSpy = vi.spyOn(providerRegistry, "resolveProvider");
    const session = createSession({ sessionId: "resolve-once" });

    session.sendMessage("Hello", { model: "claude:opus-4-7" });

    expect(resolveSpy).toHaveBeenCalledTimes(1);
    expect(resolveSpy).toHaveBeenCalledWith("claude:opus-4-7");
  });

  it("throws when trying to switch providers mid-session", () => {
    const session = createSession({ sessionId: "lock-switch" });

    session.sendMessage("First", { model: "claude:opus-4-7" });

    mockProc._stdout.push(assistantLine("OK"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    const mockProc2 = createMockProcess();
    mockSpawn.mockReturnValue(mockProc2);

    expect(() => session.sendMessage("Second", { model: "codex:gpt-5.3-codex" }))
      .toThrow('Provider mismatch: session locked to "claude"');
  });

  it("allows same provider on subsequent messages", () => {
    const session = createSession({ sessionId: "lock-same" });

    session.sendMessage("First", { model: "claude:opus-4-7" });

    mockProc._stdout.push(assistantLine("OK"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    const mockProc2 = createMockProcess();
    mockSpawn.mockReturnValue(mockProc2);

    expect(() => session.sendMessage("Second", { model: "claude:sonnet-4-6" }))
      .not.toThrow();
  });

  it("skips provider locking in test mode (command=bash)", () => {
    const session = createSession({ sessionId: "lock-test-mode", command: "bash" });

    session.sendMessage("First", { model: "codex:gpt-5.3-codex" });
    expect(session.metadata.lockedProvider).toBeUndefined();
  });

  it("persists lockedProvider in metadata.json", async () => {
    const session = createSession({ sessionId: "lock-persist" });

    session.sendMessage("Hello", { model: "claude:opus-4-7", outputStyle: "explanatory" });
    mockProc._stdout.push(assistantLine("OK"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const metaPath = join(tempDir, "sessions", "lock-persist", "metadata.json");
    const raw = await readFile(metaPath, "utf-8");
    const meta = JSON.parse(raw);
    expect(meta.lockedProvider).toBe("claude");
    expect(meta.lastRunOptions).toEqual({
      model: "claude:opus-5-6",
      planMode: false,
      thinkingLevel: "high",
      fastMode: false,
      outputStyle: "explanatory",
    });
  });

  // ── ExitPlanMode dismiss and reject responses ──────────────────────

  it("respondToToolInput ExitPlanMode dismiss persists a user message", async () => {
    const session = createSession({ sessionId: "plan-dismiss" });

    session.sendMessage("Plan this");
    mockProc._stdout.push(assistantLine("Planning"));
    mockProc._emitClose(0);
    await session.drain();

    session.respondToToolInput("ExitPlanMode", { type: "dismiss", message: "OK got it" });
    await session.drain();

    const messagesPath = join(tempDir, "sessions", "plan-dismiss", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    const dismissMsg = JSON.parse(lines[lines.length - 1]);
    expect(dismissMsg.role).toBe("user");
    expect(dismissMsg.content).toBe("OK got it");
  });

  it("respondToToolInput ExitPlanMode reject sends message with planMode", () => {
    const session = createSession({ sessionId: "plan-reject" });
    const sendSpy = vi.spyOn(session, "sendMessage").mockImplementation(() => {});

    session.respondToToolInput("ExitPlanMode", { type: "reject", message: "Change approach" });

    expect(sendSpy).toHaveBeenCalledTimes(1);
    expect(sendSpy).toHaveBeenCalledWith(
      "Change approach",
      { planMode: true },
      undefined,
      expect.stringContaining("IMPORTANT: You are still in plan mode"),
    );
  });

  it("respondToToolInput with AskUserQuestion answer preserves planMode from last message", () => {
    const session = createSession({ sessionId: "ask-plan" });
    const sendSpy = vi.spyOn(session, "sendMessage").mockImplementation(() => {});

    // Simulate that the last message was sent with planMode
    // The _lastPlanMode is set in sendMessage, but since we mock it after, we need to call it first
    // Actually, let's test the real flow
    sendSpy.mockRestore();

    session.sendMessage("Question", { planMode: true });

    mockProc._stdout.push(assistantLine("I need info"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    const mockProc2 = createMockProcess();
    mockSpawn.mockReturnValue(mockProc2);

    const sendSpy2 = vi.spyOn(session, "sendMessage").mockImplementation(() => {});

    session.respondToToolInput("AskUserQuestion", {
      type: "answer",
      answers: [{ questionIndex: 0, selectedOptions: [0] }],
    });

    // Should carry forward planMode
    expect(sendSpy2).toHaveBeenCalledWith(
      expect.any(String),
      { planMode: true },
    );
  });

  // ── Token usage capture & forwarding ──────────────────────────────────

  it("captures inputTokens/outputTokens from assistant usage and includes them in done event", async () => {
    const session = createSession({ sessionId: "tok-done" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-tok",
          role: "assistant",
          content: [{ type: "text", text: "Hello" }],
          usage: { input_tokens: 1500, output_tokens: 200 },
        },
      }) + "\n",
    );
    mockProc._stdout.push(resultLine("sess-123"));
    mockProc._emitClose(0);

    const doneMsgs = await waitForMessages(messages, "done");
    expect(doneMsgs).toHaveLength(1);
    expect(doneMsgs[0]).toMatchObject({
      type: "done",
      sessionId: "tok-done",
      inputTokens: 1500,
      outputTokens: 200,
    });
  });

  it("includes cache tokens in inputTokens total", async () => {
    const session = createSession({ sessionId: "tok-cache" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-cache",
          role: "assistant",
          content: [{ type: "text", text: "Hello" }],
          usage: {
            input_tokens: 1000,
            output_tokens: 100,
            cache_creation_input_tokens: 500,
            cache_read_input_tokens: 300,
          },
        },
      }) + "\n",
    );
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    const [doneMsg] = await waitForMessages(messages, "done");
    expect(doneMsg).toMatchObject({
      inputTokens: 1800, // 1000 + 500 + 300
      outputTokens: 100,
    });
  });

  it("captures token usage from result event when assistant has no usage", async () => {
    const session = createSession({ sessionId: "tok-result" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Reply"));
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        duration_ms: 500,
        usage: { input_tokens: 2000, output_tokens: 150 },
      }) + "\n",
    );
    mockProc._emitClose(0);

    const doneMsgs = await waitForMessages(messages, "done");
    expect(doneMsgs[0]).toMatchObject({
      inputTokens: 2000,
      outputTokens: 150,
      durationMs: 500,
    });
  });

  it("result event does NOT override assistant usage (assistant takes priority)", async () => {
    const session = createSession({ sessionId: "tok-override" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    // Assistant event with usage (actual context-window usage for last sub-call)
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-ov",
          role: "assistant",
          content: [{ type: "text", text: "Hello" }],
          usage: { input_tokens: 1000, output_tokens: 50 },
        },
      }) + "\n",
    );
    // Result event with higher (cumulative) usage — should be ignored
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        usage: { input_tokens: 3000, output_tokens: 250 },
      }) + "\n",
    );
    mockProc._emitClose(0);

    const doneMsgs = await waitForMessages(messages, "done");
    expect(doneMsgs[0]).toMatchObject({
      inputTokens: 1000,
      outputTokens: 50,
    });
  });

  it("result event usage is used as fallback when assistant has cache tokens but result has different values", async () => {
    const session = createSession({ sessionId: "tok-cache-priority" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    // Assistant event with cache tokens — sets resultInputTokens to a defined value
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-cp",
          role: "assistant",
          content: [{ type: "text", text: "Hello" }],
          usage: {
            input_tokens: 500,
            output_tokens: 80,
            cache_creation_input_tokens: 200,
            cache_read_input_tokens: 100,
          },
        },
      }) + "\n",
    );
    // Result event with larger cumulative values — should be ignored
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        usage: { input_tokens: 5000, output_tokens: 400 },
      }) + "\n",
    );
    mockProc._emitClose(0);

    const [doneMsg] = await waitForMessages(messages, "done");
    expect(doneMsg).toMatchObject({
      inputTokens: 800, // 500 + 200 + 100 from assistant event
      outputTokens: 80,
    });
  });

  it("multiple assistant events: last assistant usage wins (tool use cycles)", async () => {
    const session = createSession({ sessionId: "tok-multi-assistant" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");

    // First assistant event — initial sub-call
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-1",
          role: "assistant",
          content: [{ type: "tool_use", id: "tu1", name: "Read", input: { path: "/tmp" } }],
          usage: { input_tokens: 120_000, output_tokens: 100 },
        },
      }) + "\n",
    );

    // Tool result
    mockProc._stdout.push(
      JSON.stringify({
        type: "user",
        message: { role: "user", content: [{ type: "tool_result", tool_use_id: "tu1", content: "file content" }] },
      }) + "\n",
    );

    // Second assistant event — larger context after tool result
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-2",
          role: "assistant",
          content: [{ type: "text", text: "Here's the file" }],
          usage: { input_tokens: 140_000, output_tokens: 200 },
        },
      }) + "\n",
    );

    // Result event with cumulative total — should be ignored since assistant had usage
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        usage: { input_tokens: 260_000, output_tokens: 300 },
      }) + "\n",
    );
    mockProc._emitClose(0);

    const [doneMsg] = await waitForMessages(messages, "done");
    // Should use the LAST assistant event (140K), not the cumulative result (260K)
    expect(doneMsg).toMatchObject({
      inputTokens: 140_000,
      outputTokens: 200,
    });
  });

  it("three tool call cycles: reports last sub-call context, not cumulative total", async () => {
    const session = createSession({ sessionId: "tok-3-cycles" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");

    // Cycle 1: 120K tokens
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-c1",
          role: "assistant",
          content: [{ type: "tool_use", id: "tu1", name: "Read", input: {} }],
          usage: { input_tokens: 120_000, output_tokens: 50 },
        },
      }) + "\n",
    );
    mockProc._stdout.push(userLine([{ tool_use_id: "tu1", content: "data" }]));

    // Cycle 2: 140K tokens (context grew)
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-c2",
          role: "assistant",
          content: [{ type: "tool_use", id: "tu2", name: "Grep", input: {} }],
          usage: { input_tokens: 140_000, output_tokens: 80 },
        },
      }) + "\n",
    );
    mockProc._stdout.push(userLine([{ tool_use_id: "tu2", content: "matches" }]));

    // Cycle 3: 174K tokens (context grew more)
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-c3",
          role: "assistant",
          content: [{ type: "text", text: "Done" }],
          usage: { input_tokens: 174_000, output_tokens: 120 },
        },
      }) + "\n",
    );

    // Result event: cumulative total across all cycles (434K)
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        usage: { input_tokens: 434_000, output_tokens: 250 },
      }) + "\n",
    );
    mockProc._emitClose(0);

    const doneMsgs = await waitForMessages(messages, "done");
    // Must show the last sub-call (174K), NOT the cumulative 434K
    expect(doneMsgs[0]).toMatchObject({
      inputTokens: 174_000,
      outputTokens: 120,
    });
  });

  it("assistant usage with zero input_tokens still counts as defined (blocks result fallback)", async () => {
    const session = createSession({ sessionId: "tok-zero" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-z",
          role: "assistant",
          content: [{ type: "text", text: "Hi" }],
          usage: { input_tokens: 0, output_tokens: 10 },
        },
      }) + "\n",
    );
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        usage: { input_tokens: 5000, output_tokens: 300 },
      }) + "\n",
    );
    mockProc._emitClose(0);

    const doneMsgs = await waitForMessages(messages, "done");
    // 0 is a defined value — result should NOT override
    expect(doneMsgs[0]).toMatchObject({
      inputTokens: 0,
      outputTokens: 10,
    });
  });

  it("result event cache tokens are aggregated correctly when used as fallback", async () => {
    const session = createSession({ sessionId: "tok-result-cache" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    // Assistant line with NO usage
    mockProc._stdout.push(assistantLine("Reply"));
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        usage: {
          input_tokens: 800,
          output_tokens: 60,
          cache_creation_input_tokens: 400,
          cache_read_input_tokens: 200,
        },
      }) + "\n",
    );
    mockProc._emitClose(0);

    const doneMsgs = await waitForMessages(messages, "done");
    expect(doneMsgs[0]).toMatchObject({
      inputTokens: 1400, // 800 + 400 + 200
      outputTokens: 60,
    });
  });

  it("result duration is always captured regardless of token priority", async () => {
    const session = createSession({ sessionId: "tok-duration" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-d",
          role: "assistant",
          content: [{ type: "text", text: "Reply" }],
          usage: { input_tokens: 5000, output_tokens: 100 },
        },
      }) + "\n",
    );
    // Result event: tokens should be ignored, but duration should be captured
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        duration_ms: 3500,
        usage: { input_tokens: 9000, output_tokens: 500 },
      }) + "\n",
    );
    mockProc._emitClose(0);

    const [doneMsg] = await waitForMessages(messages, "done");
    expect(doneMsg).toMatchObject({
      inputTokens: 5000, // from assistant, not result
      outputTokens: 100,
      durationMs: 3500, // from result — always captured
    });
  });

  it("persists correct tokens in messages.jsonl when result has higher values", async () => {
    const session = createSession({ sessionId: "tok-persist-priority" });

    session.sendMessage("Hi");
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-pp",
          role: "assistant",
          content: [{ type: "text", text: "Hi back" }],
          usage: { input_tokens: 80_000, output_tokens: 400 },
        },
      }) + "\n",
    );
    mockProc._stdout.push(
      JSON.stringify({
        type: "result",
        session_id: "s1",
        usage: { input_tokens: 250_000, output_tokens: 1200 },
      }) + "\n",
    );
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "tok-persist-priority", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    const assistantMsg = JSON.parse(lines[1]);
    // Persisted value should be from assistant event (80K), not result (250K)
    expect(assistantMsg.inputTokens).toBe(80_000);
    expect(assistantMsg.outputTokens).toBe(400);
  });

  it("persists inputTokens/outputTokens in assistant message", async () => {
    const session = createSession({ sessionId: "tok-persist" });

    session.sendMessage("Hi");
    mockProc._stdout.push(
      JSON.stringify({
        type: "assistant",
        message: {
          id: "msg-tp",
          role: "assistant",
          content: [{ type: "text", text: "Hi back" }],
          usage: { input_tokens: 5000, output_tokens: 400 },
        },
      }) + "\n",
    );
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    await session.drain();

    const messagesPath = join(tempDir, "sessions", "tok-persist", "messages.jsonl");
    const raw = await readFile(messagesPath, "utf-8");
    const lines = raw.split("\n").filter(Boolean);
    expect(lines.length).toBe(2);

    const assistantMsg = JSON.parse(lines[1]);
    expect(assistantMsg.inputTokens).toBe(5000);
    expect(assistantMsg.outputTokens).toBe(400);
  });

  it("done event has no token fields when no usage data is available", async () => {
    const session = createSession({ sessionId: "tok-none" });
    const messages: WsOutgoing[] = [];
    session.on("message", (msg) => messages.push(msg));

    session.sendMessage("Hi");
    mockProc._stdout.push(assistantLine("Reply"));
    mockProc._stdout.push(resultLine());
    mockProc._emitClose(0);

    const doneMsgs = await waitForMessages(messages, "done");
    expect(doneMsgs).toHaveLength(1);
    if (doneMsgs[0].type === "done") {
      expect(doneMsgs[0].inputTokens).toBeUndefined();
      expect(doneMsgs[0].outputTokens).toBeUndefined();
    }
  });
});
