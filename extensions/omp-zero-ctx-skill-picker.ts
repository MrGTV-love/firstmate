// Native omp (Oh My Pi) extension for Firstmate's zero-context per-turn skill picker.
// Load with `-e extensions/omp-zero-ctx-skill-picker.ts` alongside `skills.manualSkills: ["*"]`
// and `skills.enableSkillCommands: true`.
//
// The select call passes no --turn-id: omp exposes no per-prompt id, so the CLI derives a
// retry-safe one from the session's committed turn count.
//
// Hooks:
//   - before_agent_start: calls bin/fm-skill-turn.mjs select (--harness omp) and injects
//     delivered <active-skill> blocks + any <mandatory-skill-candidate> notices as a hidden
//     custom message (display: false) without altering systemPrompt (preserving prompt cache).
//     Native `/skill:<name>` prompts are left to omp's built-in manual expansion to avoid duplication.
//   - session_compact: calls bin/fm-skill-turn.mjs compact to clear inline dedup state while
//     preserving active_skills so the next turn re-inlines full SKILL.md bodies.

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const FM_ROOT = path.resolve(__dirname, "..");
const TURN_CLI = path.join(FM_ROOT, "bin", "fm-skill-turn.mjs");
const NODE_BIN = process.env.FM_NODE_BIN || "node";

function resolveSessionId(ctx: any, workspace: string): string {
  if (process.env.FM_SKILL_SESSION_ID) return process.env.FM_SKILL_SESSION_ID;
  try {
    const sid = ctx?.sessionManager?.getSessionId?.();
    if (typeof sid === "string" && sid.trim()) return sid.trim();
  } catch {}
  return "omp-" + createHash("sha256").update(path.resolve(workspace)).digest("hex").slice(0, 12);
}

function resolveStateDir(): string {
  return process.env.FM_SKILL_STATE_DIR || path.join(os.homedir(), ".cache", "fm-skills", "sessions");
}

function appendReceipt(record: Record<string, unknown>): void {
  const logPath = process.env.FM_SKILL_RECEIPT_LOG;
  if (!logPath) return;
  try {
    fs.appendFileSync(logPath, JSON.stringify(record) + "\n", { mode: 0o600 });
  } catch {}
}

function extractLastAssistantSummary(ctx: any): string {
  try {
    const entries = ctx?.sessionManager?.getEntries?.() || [];
    for (let i = entries.length - 1; i >= 0; i--) {
      const msg = entries[i]?.message;
      if (msg && msg.role === "assistant") {
        const content = msg.content;
        if (typeof content === "string") return content.slice(0, 400);
        if (Array.isArray(content)) {
          const txt = content
            .filter((b: any) => b && b.type === "text" && typeof b.text === "string")
            .map((b: any) => b.text)
            .join(" ");
          if (txt) return txt.slice(0, 400);
        }
      }
    }
  } catch {}
  return "";
}

export default function ompZeroCtxSkillPicker(pi: any): void {
  pi.on("session_compact", async (_event: any, ctx: any) => {
    const workspace = process.env.FM_SKILL_WORKSPACE || ctx?.cwd || process.cwd();
    const sessionId = resolveSessionId(ctx, workspace);
    const stateDir = resolveStateDir();
    try {
      const raw = execFileSync(
        NODE_BIN,
        [TURN_CLI, "compact", "--session-id", sessionId, "--state-dir", stateDir],
        { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }
      );
      appendReceipt({ event: "compact", session_id: sessionId, result: JSON.parse(raw) });
    } catch {}
  });

  pi.on("before_agent_start", async (event: any, ctx: any) => {
    const prompt = typeof event?.prompt === "string" ? event.prompt : "";
    if (!prompt.trim()) return undefined;
    // Let omp expand native /skill:<name> commands directly without duplicating the skill body.
    if (/^\/skill:[a-z0-9][a-z0-9_-]*\b/i.test(prompt.trim())) return undefined;

    const workspace = process.env.FM_SKILL_WORKSPACE || ctx?.cwd || process.cwd();
    const sessionId = resolveSessionId(ctx, workspace);
    const stateDir = resolveStateDir();
    const fmHome = process.env.FM_HOME || FM_ROOT;
    const configDir = process.env.FM_CONFIG_OVERRIDE || path.join(fmHome, "config");
    const assistantSummary = extractLastAssistantSummary(ctx);

    const args = [
      TURN_CLI,
      "select",
      "--session-id", sessionId,
      "--workspace", workspace,
      "--harness", "omp",
      "--fm-home", fmHome,
      "--fm-root", FM_ROOT,
      "--config-dir", configDir,
      "--state-dir", stateDir,
    ];
    if (process.env.FM_SKILL_CACHE_PATH) args.push("--cache", process.env.FM_SKILL_CACHE_PATH);
    if (process.env.FM_SKILL_PROFILE) args.push("--profile", process.env.FM_SKILL_PROFILE);
    if (process.env.FM_SKILL_ONLY_ROOTS === "1") args.push("--only-roots");
    if (process.env.FM_SKILL_EXTRA_ROOTS) {
      for (const spec of process.env.FM_SKILL_EXTRA_ROOTS.split(":")) {
        if (spec.trim()) args.push("--root", spec.trim());
      }
    }

    let result: any;
    try {
      const raw = execFileSync(NODE_BIN, args, {
        input: JSON.stringify({ prompt, assistant_summary: assistantSummary }),
        encoding: "utf8",
        stdio: ["pipe", "pipe", "ignore"],
      });
      result = JSON.parse(raw);
    } catch {
      return undefined;
    }

    appendReceipt({ event: "before_agent_start", session_id: sessionId, turn_id: result?.turn_id, result });

    const rendered = typeof result?.rendered_context === "string" ? result.rendered_context : "";
    if (!rendered.trim()) return undefined;

    return {
      message: {
        customType: "fm-skill-delivery",
        content: rendered,
        display: false,
      },
    };
  });
}
