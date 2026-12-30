import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const REQUEST_TIMEOUT_MS = 10_000;
const CONTEXT_MAX_LENGTH = 100_000;
const LOGS_MAX_LENGTH = 500_000;
const TRUNCATION_MARKER = "\n… [truncated] …\n";
const EXTENSION_NAME = "tax-push";

export function truncatePayloadText(value: string, maxLength: number): string {
  if (value.length <= maxLength) return value;
  if (maxLength <= TRUNCATION_MARKER.length) return value.slice(0, maxLength);

  const contentLength = maxLength - TRUNCATION_MARKER.length;
  const headLength = Math.ceil(contentLength / 2);
  const tailLength = Math.floor(contentLength / 2);
  return `${value.slice(0, headLength)}${TRUNCATION_MARKER}${value.slice(-tailLength)}`;
}

type AnyMessage = {
  role?: string;
  content?: unknown;
  stopReason?: string;
  errorMessage?: string;
  diagnostics?: unknown;
};

type TurnResult = {
  key: string;
  prompt: string;
  title: string;
  body: string;
  logs: string;
  outcome: "completed" | "failed" | "stopped";
  attempts: number;
  category?: string;
  suggestion?: string;
};

type SessionMessageEntry = {
  type?: string;
  id?: string;
  message?: AnyMessage;
};

function partToText(part: unknown): string {
  if (typeof part === "string") return part;
  if (!part || typeof part !== "object") return "";

  const value = part as Record<string, unknown>;
  if (value.type === "text" && typeof value.text === "string") return value.text;
  if (value.type === "thinking" && typeof value.thinking === "string") return value.thinking;
  if (value.type === "image") return "[image]";
  if (value.type === "toolCall") {
    const name = typeof value.name === "string" ? value.name : "unknown";
    return `[toolCall:${name}]`;
  }
  return "";
}

function contentToText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map(partToText).filter((text) => text.length > 0).join("\n");
}

function cleanErrorText(value: string, maxLength = 500): string {
  let text = value;
  if (/<[a-z][\s\S]*>/i.test(text)) {
    text = text
      .replace(/<style\b[^>]*>[\s\S]*?<\/style>/gi, " ")
      .replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, " ")
      .replace(/<svg\b[^>]*>[\s\S]*?<\/svg>/gi, " ")
      .replace(/<head\b[^>]*>[\s\S]*?<\/head>/gi, " ")
      .replace(/<[^>]+>/g, " ");
  }
  text = text
    .replace(/&nbsp;/gi, " ")
    .replace(/&amp;/gi, "&")
    .replace(/&lt;/gi, "<")
    .replace(/&gt;/gi, ">")
    .replace(/&quot;/gi, '"')
    .replace(/&#39;/gi, "'")
    .replace(/\s+/g, " ")
    .trim();
  if (text.length <= maxLength) return text;
  return `${text.slice(0, maxLength - 1).trimEnd()}…`;
}

function diagnosticMessages(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  const messages: string[] = [];
  for (const item of value) {
    if (!item || typeof item !== "object") continue;
    const diagnostic = item as Record<string, unknown>;
    if (typeof diagnostic.message === "string") messages.push(diagnostic.message);
    const error = diagnostic.error;
    if (error && typeof error === "object" && typeof (error as Record<string, unknown>).message === "string") {
      messages.push((error as Record<string, string>).message);
    }
  }
  return messages.map((message) => cleanErrorText(message)).filter(Boolean);
}

function messageFailure(message: AnyMessage, agentDisplayName: string): string | undefined {
  const diagnostics = diagnosticMessages(message.diagnostics);
  if (diagnostics.length > 0) return diagnostics[diagnostics.length - 1];
  if (typeof message.errorMessage === "string" && message.errorMessage.trim()) {
    return cleanErrorText(message.errorMessage);
  }
  if (message.stopReason === "error") return `${agentDisplayName} stopped with an unspecified provider error`;
  return undefined;
}

function classifyFailure(errors: string[]): { category: string; suggestion: string } {
  const text = errors.join(" ").toLowerCase();
  if (/websocket|vpn|dns|ssl|timeout|timed out|connection|unable to load site|network|eof|resolve/.test(text)) {
    return { category: "network", suggestion: "Check VPN and network connection, then retry" };
  }
  if (/401|403|unauthori[sz]ed|authentication|api key|token expired|invalid token/.test(text)) {
    return { category: "auth", suggestion: "Check provider authentication and retry" };
  }
  if (/429|rate.?limit|too many requests|quota/.test(text)) {
    return { category: "rate_limit", suggestion: "Wait for the provider limit to reset, then retry" };
  }
  if (/cancel|abort|interrupt/.test(text)) {
    return { category: "cancelled", suggestion: "Retry if the cancellation was accidental" };
  }
  if (/\b5\d\d\b|provider|overloaded|unavailable/.test(text)) {
    return { category: "provider", suggestion: "Retry later or switch provider" };
  }
  return { category: "unknown", suggestion: "Inspect the error and retry" };
}

function makeNotificationBody(text: string, emptyBody: string, maxLength = 180): string {
  const oneLine = text.replace(/\s+/g, " ").trim();
  if (!oneLine) return emptyBody;
  if (oneLine.length <= maxLength) return oneLine;
  return `${oneLine.slice(0, maxLength - 1).trimEnd()}…`;
}

function getContextEntries(ctx: { sessionManager?: { buildContextEntries?: () => unknown[]; getBranch?: () => unknown[] } }) {
  return ctx.sessionManager?.buildContextEntries?.() ?? ctx.sessionManager?.getBranch?.() ?? [];
}

export function analyzeTurn(
  entries: unknown[],
  fallbackAssistant: { id?: string; message: AnyMessage } | undefined,
  fallbackPrompt: string,
  agentName: "pi" | "omp" = "pi",
): TurnResult {
  const agentDisplayName = agentName === "pi" ? "Pi" : "OMP";
  let userIndex = -1;
  let prompt = fallbackPrompt.trim();
  for (let index = entries.length - 1; index >= 0; index--) {
    const entry = entries[index] as SessionMessageEntry;
    if (entry?.type === "message" && entry.message?.role === "user") {
      userIndex = index;
      prompt = contentToText(entry.message.content).trim() || prompt;
      break;
    }
  }

  const assistants: Array<{ id?: string; message: AnyMessage }> = [];
  for (let index = userIndex + 1; index < entries.length; index++) {
    const entry = entries[index] as SessionMessageEntry;
    if (entry?.type === "message" && entry.message?.role === "assistant") {
      assistants.push({ id: entry.id, message: entry.message });
    }
  }
  if (assistants.length === 0 && fallbackAssistant?.message.role === "assistant") assistants.push(fallbackAssistant);

  const successful = [...assistants].reverse().find((item) => contentToText(item.message.content).trim());
  const failures: Array<{ id?: string; error: string }> = [];
  for (const item of assistants) {
    const error = messageFailure(item.message, agentDisplayName);
    if (error) failures.push({ id: item.id, error });
  }
  const last = assistants[assistants.length - 1];

  if (successful) {
    const logs = contentToText(successful.message.content).trim();
    return {
      key: `${last?.id ?? successful.id ?? "event"}:${prompt}:${logs.length}`,
      prompt,
      title: `${agentName} completed`,
      body: makeNotificationBody(logs, `${agentName} completed`),
      logs,
      outcome: "completed",
      attempts: Math.max(1, assistants.length),
    };
  }

  if (failures.length > 0) {
    const errors = failures.map((item) => item.error);
    const classification = classifyFailure(errors);
    const attempts = failures.length;
    const latest = errors[errors.length - 1];
    return {
      key: `${last?.id ?? "error"}:${prompt}:${attempts}:${latest}`,
      prompt,
      title: `${agentName} failed`,
      body: makeNotificationBody(
        `${classification.category} error after ${attempts} attempt${attempts === 1 ? "" : "s"}: ${latest}`,
        `${agentName} failed`,
      ),
      logs: errors.map((error, index) => `Attempt ${index + 1}: ${error}`).join("\n"),
      outcome: "failed",
      attempts,
      category: classification.category,
      suggestion: classification.suggestion,
    };
  }

  return {
    key: `${last?.id ?? "stopped"}:${prompt}:empty`,
    prompt,
    title: `${agentName} stopped`,
    body: `${agentDisplayName} stopped without a final response`,
    logs: `${agentDisplayName} settled without assistant output or a reported error.`,
    outcome: "stopped",
    attempts: assistants.length,
    category: "unknown",
    suggestion: "Inspect the session and retry",
  };
}

async function fetchWithTimeout(url: string, init: RequestInit, timeoutMs: number): Promise<Response> {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), timeoutMs);
  try {
    return await fetch(url, { ...init, signal: controller.signal });
  } finally {
    clearTimeout(timeout);
  }
}

async function postPush(endpoint: string, payload: Record<string, string>, apiKey: string): Promise<string> {
  const response = await fetchWithTimeout(endpoint, {
    method: "POST",
    headers: {
      "Authorization": `Bearer ${apiKey}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(payload),
  }, REQUEST_TIMEOUT_MS);

  const responseText = await response.text();
  if (!response.ok) {
    throw new Error(`HTTP ${response.status}${responseText ? `: ${responseText.slice(0, 500)}` : ""}`);
  }

  let result: { task_id?: unknown };
  try {
    result = JSON.parse(responseText) as { task_id?: unknown };
  } catch {
    throw new Error("backend returned invalid JSON");
  }
  if (typeof result.task_id !== "string" || !result.task_id) {
    throw new Error("backend response does not contain task_id");
  }
  return result.task_id;
}

async function markTaskRead(endpoint: string, apiKey: string): Promise<void> {
  const response = await fetchWithTimeout(endpoint, {
    method: "POST",
    headers: { "Authorization": `Bearer ${apiKey}` },
  }, REQUEST_TIMEOUT_MS);
  if (!response.ok) {
    const responseText = await response.text();
    throw new Error(`HTTP ${response.status}${responseText ? `: ${responseText.slice(0, 500)}` : ""}`);
  }
}

function log(
  ctx: { hasUI?: boolean; ui?: { notify?: (message: string, level?: "info" | "warning" | "error") => void } },
  message: string,
  level: "info" | "warning" | "error" = "info",
) {
  if (!ctx.hasUI) {
    console.log(`[${EXTENSION_NAME}] ${message}`);
    return;
  }
  try {
    ctx.ui?.notify?.(message, level);
  } catch {
    // Ignore stale/no-op UI contexts.
  }
}

function logQuietly(ctx: { hasUI?: boolean }, message: string, level: "info" | "warning" = "info") {
  if (process.env.TAX_PUSH_DEBUG !== "1" || ctx.hasUI) return;
  const output = `[${EXTENSION_NAME}] ${message}`;
  if (level === "warning") console.warn(output);
  else console.log(output);
}

export default function (pi: ExtensionAPI) {
  type TerminalIdentity = { hostId: string; terminalHandle: string };
  type SentTask = TerminalIdentity & { taskId: string };

  let currentPrompt = "";
  let lastAssistantFromEvent: { id?: string; message: AnyMessage } | undefined;
  let lastSentKey: string | undefined;
  let inFlightKey: string | undefined;
  let inFlightIdentity: TerminalIdentity | undefined;
  const sentTasks: SentTask[] = [];
  const readRequested = new Set<string>();

  const getTerminalIdentity = (): TerminalIdentity => ({
    hostId: process.env.TAX_HOST_ID?.trim() || "mac-main",
    terminalHandle: process.env.ORCA_TERMINAL_HANDLE?.trim() || "",
  });
  const identityKey = (identity: TerminalIdentity) => `${identity.hostId}\u0000${identity.terminalHandle}`;

  const markTasksRead = (ctx: { hasUI?: boolean }, identity: TerminalIdentity) => {
    if (!identity.terminalHandle) return;
    const apiKey = process.env.TAX_API_KEY?.trim();
    const server = process.env.TAX_SERVER?.trim() || "";
    if (!apiKey || !server) return;

    const tasks = sentTasks.filter(
      (task) => task.hostId === identity.hostId && task.terminalHandle === identity.terminalHandle,
    );
    for (const task of tasks) {
      const index = sentTasks.indexOf(task);
      if (index >= 0) sentTasks.splice(index, 1);
      void (async () => {
        try {
          await markTaskRead(`${server.replace(/\/+$/, "")}/task/${encodeURIComponent(task.taskId)}/read`, apiKey);
        } catch (error) {
          const message = error instanceof Error ? error.message : String(error);
          logQuietly(ctx, `Failed to mark push as read: ${message}`, "warning");
        }
      })();
    }
  };

  const requestRead = (ctx: { hasUI?: boolean }, identity: TerminalIdentity) => {
    markTasksRead(ctx, identity);
    if (inFlightIdentity && identityKey(inFlightIdentity) === identityKey(identity)) {
      readRequested.add(identityKey(identity));
    }
  };

  pi.on("before_agent_start", async (event, ctx) => {
    currentPrompt = typeof event.prompt === "string" ? event.prompt : contentToText(event.prompt);
    lastAssistantFromEvent = undefined;
    requestRead(ctx, getTerminalIdentity());
  });

  pi.on("message_end", async (event) => {
    if (event.message?.role !== "assistant") return;
    lastAssistantFromEvent = { message: event.message };
  });

  pi.on("agent_settled", async (_event, ctx) => {
    try {
      const apiKey = process.env.TAX_API_KEY?.trim();
      if (!apiKey) {
        log(ctx, "TAX_API_KEY is not set; skip push notification", "warning");
        return;
      }

      const server = process.env.TAX_SERVER?.trim() || "";
      if (!server) {
        log(ctx, "TAX_SERVER is not set; skip push notification", "warning");
        return;
      }
      const endpoint = `${server.replace(/\/+$/, "")}/push`;

      const terminalIdentity = getTerminalIdentity();
      const orcaTerminalHandle = terminalIdentity.terminalHandle;
      if (!orcaTerminalHandle) {
        log(ctx, "ORCA_TERMINAL_HANDLE is not set; skip push notification", "warning");
        return;
      }

      const entries = getContextEntries(ctx);
      const result = analyzeTurn(entries, lastAssistantFromEvent, currentPrompt);
      if (result.key === lastSentKey || result.key === inFlightKey) return;
      inFlightKey = result.key;
      inFlightIdentity = terminalIdentity;

      const metadata = {
        source: "pi-extension",
        agent: "pi",
        app: "tax",
        host_id: process.env.TAX_HOST_ID?.trim() || "mac-main",
        orca_terminal_handle: orcaTerminalHandle,
        orca_worktree_id: process.env.ORCA_WORKTREE_ID?.trim() || process.env.ORCA_WORKSPACE_ID?.trim() || "",
        orca_tab_id: process.env.ORCA_TAB_ID?.trim() || "",
        orca_pane_key: process.env.ORCA_PANE_KEY?.trim() || "",
      };
      const sessionFile = ctx.sessionManager?.getSessionFile?.() || process.env.PI_SESSION_FILE?.trim() || "";
      const context = [
        `Command: pi -p ${result.prompt}`,
        `Outcome: ${result.outcome}`,
        `Attempts: ${result.attempts}`,
        result.category ? `Category: ${result.category}` : "",
        result.suggestion ? `Suggested action: ${result.suggestion}` : "",
        `Directory: ${ctx.cwd}`,
        sessionFile ? `Session: ${sessionFile}` : "",
      ].filter(Boolean).join("\n");
      try {
        const taskId = await postPush(endpoint, {
          title: result.title,
          body: result.body,
          context: truncatePayloadText(context, CONTEXT_MAX_LENGTH),
          logs: truncatePayloadText(result.logs, LOGS_MAX_LENGTH),
          ...metadata,
        }, apiKey);
        lastSentKey = result.key;
        const task = { taskId, hostId: terminalIdentity.hostId, terminalHandle: terminalIdentity.terminalHandle };
        sentTasks.push(task);
        const taskIdentityKey = identityKey(terminalIdentity);
        if (readRequested.delete(taskIdentityKey)) markTasksRead(ctx, terminalIdentity);
      } finally {
        if (inFlightKey === result.key) {
          inFlightKey = undefined;
          inFlightIdentity = undefined;
          if (!lastSentKey || lastSentKey !== result.key) readRequested.delete(identityKey(terminalIdentity));
        }
      }
      logQuietly(ctx, "Push sent");
    } catch (error) {
      inFlightKey = undefined;
      const message = error instanceof Error ? error.message : String(error);
      log(ctx, `Failed to send push notification: ${message}`, "warning");
    }
  });
}
