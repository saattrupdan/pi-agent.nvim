import { readFileSync, writeFileSync } from "node:fs";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
  const path = process.env.PI_AGENT_STATUS_FILE;
  if (!path) return;

  let working = false;
  try {
    working = readFileSync(path, "utf8").trim() === "working";
  } catch {
    // A new Pi pane has no status file to inherit.
  }
  let sessionStarted = false;
  let awaitingInput = false;
  let completedRuns = 0;
  let finished = false;
  let loopActive = false;
  let loopIteration = false;
  let sessionId: string | undefined;
  const background = new Map<string, number>();
  const hasBackgroundJobs = () => [...background.values()].some((count) => count > 0);

  function publish() {
    try {
      const status = awaitingInput
        ? "need_input"
        : working || loopActive || hasBackgroundJobs()
          ? "working"
          : finished
            ? `finished:${completedRuns}`
            : "idle";
      writeFileSync(path, status);
    } catch {
      // An unavailable status file must not interrupt Pi.
    }
  }

  pi.events.on("loop:state", (data: { active: boolean }) => {
    loopActive = data.active;
    if (loopActive) {
      loopIteration = true;
      finished = false;
    }
    publish();
  });
  pi.events.on("loop:completed", (data: { outcome: string }) => {
    finished = data.outcome === "finished";
    if (finished) completedRuns += 1;
    publish();
  });

  pi.events.on("background:state", (data: { owner: string; sessionId: string; count: number }) => {
    if (data.sessionId !== sessionId) return;
    if (data.count > 0) {
      background.set(data.owner, data.count);
      finished = false;
    }
    else background.delete(data.owner);
    publish();
  });

  publish();
  pi.on("session_start", (_event, ctx) => {
    sessionId = ctx.sessionManager.getSessionId();
    background.clear();
    pi.events.emit("background:request-state");
    if (sessionStarted) working = false;
    sessionStarted = true;
    awaitingInput = false;
    finished = false;
    loopIteration = false;
    pi.events.emit("loop:request-state");
    publish();
  });
  pi.on("before_agent_start", () => {
    working = true;
    finished = false;
    publish();
  });
  pi.on("agent_start", () => {
    loopIteration = loopActive;
    working = true;
    finished = false;
    publish();
  });
  pi.on("agent_settled", () => {
    working = false;
    if (!loopIteration && !hasBackgroundJobs()) {
      finished = true;
      completedRuns += 1;
    }
    publish();
  });
  pi.on("ui_prompt_start", () => {
    awaitingInput = true;
    publish();
  });
  pi.on("ui_prompt_end", () => {
    awaitingInput = false;
    publish();
  });
}
