import { spawnSync } from "node:child_process";
import { existsSync, lstatSync, readdirSync, readFileSync, realpathSync, unlinkSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const operationalInputScript =
  process.env.FM_OPERATIONAL_INPUT_SCRIPT ||
  resolve(dirname(fileURLToPath(import.meta.url)), "../../../bin/fm-operational-input.sh");

export const FIRSTMATE_CURRENT_OPERATIONAL_KINDS = [
  "session-start",
  "watcher",
  "turn-end-guard",
  "away-supervisor",
  "from-firstmate",
  "launch-brief",
  "branch-outcome",
] as const;

export type FirstmateCurrentOperationalKind =
  (typeof FIRSTMATE_CURRENT_OPERATIONAL_KINDS)[number];

type OperationalInputCommand = "encode" | "classify" | "kind";

export type FirstmatePosture = "supervisor" | "repair-slot" | "direct-dev" | "inert";

export type ResolvedFirstmatePosture = {
  posture: FirstmatePosture;
  source: string;
  effectiveHome: string;
  effectiveState: string;
  effectiveConfig: string;
};

function isValidPostureMode(value: string | undefined): value is "supervisor" | "repair-slot" | "direct-dev" {
  return value === "supervisor" || value === "repair-slot" || value === "direct-dev";
}

function canonicalizeDir(dir: string): string {
  if (!dir) return dir;
  try {
    return realpathSync(dir);
  } catch {
    return resolve(dir);
  }
}

function isRegularNonSymlinkFile(filePath: string): boolean {
  try {
    const st = lstatSync(filePath);
    return st.isFile() && !st.isSymbolicLink();
  } catch {
    return false;
  }
}

function isSecondmateHome(dir: string): boolean {
  const marker = join(dir, ".fm-secondmate-home");
  if (!isRegularNonSymlinkFile(marker)) return false;
  try {
    const id = (readFileSync(marker, "utf8").split(/\r?\n/)[0] ?? "").replace(/\s+/g, "");
    return id.length > 0 && /^[A-Za-z0-9._-]+$/.test(id);
  } catch {
    return false;
  }
}


function hasGitMarker(dir: string): boolean {
  try {
    lstatSync(join(dir, ".git"));
    return true;
  } catch {
    return false;
  }
}

function isLinkedGitWorktree(dir: string): boolean {
  try {
    const st = lstatSync(join(dir, ".git"));
    return st.isFile();
  } catch {
    return false;
  }
}

function pathLexists(filePath: string): boolean {
  try {
    lstatSync(filePath);
    return true;
  } catch {
    return false;
  }
}

function readPostureConfigFile(
  filePath: string,
): { status: "valid"; mode: "supervisor" | "repair-slot" | "direct-dev" } | { status: "absent" | "invalid" } {
  if (!pathLexists(filePath)) return { status: "absent" };
  if (!isRegularNonSymlinkFile(filePath)) return { status: "invalid" };
  try {
    for (const rawLine of readFileSync(filePath, "utf8").split(/\r?\n/)) {
      const token = rawLine.replace(/#.*$/, "").trim();
      if (!token) continue;
      return isValidPostureMode(token) ? { status: "valid", mode: token } : { status: "invalid" };
    }
  } catch {
    return { status: "invalid" };
  }
  return { status: "absent" };
}

function safeSessionKey(rawId: string | undefined): string | undefined {
  if (!rawId || rawId.length > 128) return undefined;
  if (!/^[A-Za-z0-9._:-]+$/.test(rawId)) return undefined;
  return rawId.replace(/_/g, "__").replace(/:/g, "_c");
}

function isPidAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 1) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (err: unknown) {
    return (err as { code?: string } | undefined)?.code === "EPERM";
  }
}

function readPidBirth(pid: number): string {
  try {
    const res = spawnSync("ps", ["-o", "lstart=", "-p", String(pid)], {
      encoding: "utf8",
      env: { ...process.env, TZ: "UTC", LC_ALL: "C" },
    });
    if (res.status !== 0) return "";
    return (res.stdout ?? "").replace(/\s+/g, " ").trim();
  } catch {
    return "";
  }
}

function parseOverrideEnvFile(filePath: string): { posture?: "supervisor" | "repair-slot" | "direct-dev"; pidIdentity?: string } | undefined {
  if (!isRegularNonSymlinkFile(filePath)) return undefined;
  try {
    let posture: "supervisor" | "repair-slot" | "direct-dev" | undefined;
    let pidIdentity: string | undefined;
    for (const line of readFileSync(filePath, "utf8").split(/\r?\n/)) {
      const eq = line.indexOf("=");
      if (eq <= 0) continue;
      const key = line.slice(0, eq);
      const val = line.slice(eq + 1);
      if (key === "posture" && isValidPostureMode(val)) posture = val;
      if (key === "pid_identity") pidIdentity = val;
    }
    return posture ? { posture, pidIdentity } : undefined;
  } catch {
    return undefined;
  }
}

export function resolveFirstmateEffectivePaths(
  root: string,
  home?: string,
  stateOverride?: string,
  configOverride?: string,
): { effectiveRoot: string; effectiveHome: string; effectiveState: string; effectiveConfig: string } {
  const canonRoot = canonicalizeDir(root);
  const canonHome = canonicalizeDir(home || canonRoot);
  let ignoreForeign = false;
  if (canonHome && canonHome !== canonRoot && !isSecondmateHome(canonHome) && hasGitMarker(canonHome)) {
    if (
      pathLexists(join(canonRoot, "config", "home-posture")) ||
      isRegularNonSymlinkFile(join(canonRoot, ".fm-dev-checkout")) ||
      (!isSecondmateHome(canonRoot) && isLinkedGitWorktree(canonRoot))
    ) {
      ignoreForeign = true;
    }
  }
  const effectiveHome = ignoreForeign ? canonRoot : (canonHome || canonRoot);
  const effectiveState = ignoreForeign ? join(canonRoot, "state") : (stateOverride || join(effectiveHome, "state"));
  const effectiveConfig = ignoreForeign ? join(canonRoot, "config") : (configOverride || join(effectiveHome, "config"));
  return { effectiveRoot: canonRoot, effectiveHome, effectiveState, effectiveConfig };
}

function matchSessionOverride(
  sessionsDir: string,
  sessionId?: string,
): "supervisor" | "repair-slot" | "direct-dev" | undefined {
  try {
    const st = lstatSync(sessionsDir);
    if (!st.isDirectory() || st.isSymbolicLink()) return undefined;
  } catch {
    return undefined;
  }

  let entries: string[];
  try {
    entries = readdirSync(sessionsDir);
  } catch {
    return undefined;
  }
  const livePidEntries = new Set<string>();
  for (const name of entries) {
    if (!name.startsWith("pid-") || !name.endsWith(".env")) continue;
    const full = join(sessionsDir, name);
    const numStr = name.slice(4, -4);
    const pidNum = /^\d+$/.test(numStr) ? Number.parseInt(numStr, 10) : NaN;
    if (!isRegularNonSymlinkFile(full) || !Number.isInteger(pidNum) || !isPidAlive(pidNum)) {
      try { unlinkSync(full); } catch {}
      continue;
    }
    livePidEntries.add(name);
  }

  const candidateIds: string[] = [];
  if (sessionId) candidateIds.push(sessionId);
  const envPiSid = process.env.PI_SESSION_ID;
  const ownerPid = process.env.PI_TERMINAL_OWNER_PID;
  if (envPiSid && (!ownerPid || ownerPid === String(process.pid) || ownerPid === String(process.ppid))) {
    if (!candidateIds.includes(envPiSid)) candidateIds.push(envPiSid);
  }
  for (const cid of candidateIds) {
    const safe = safeSessionKey(cid);
    if (!safe) continue;
    const rec = parseOverrideEnvFile(join(sessionsDir, `conv-${safe}.env`));
    if (rec?.posture) return rec.posture;
  }

  if (livePidEntries.size === 0) return undefined;

  const candidatePids: number[] = [];
  let walkPid = process.pid;
  for (let hop = 0; hop < 16 && Number.isInteger(walkPid) && walkPid > 1; hop += 1) {
    if (candidatePids.includes(walkPid)) break;
    candidatePids.push(walkPid);
    if (hop === 0 && Number.isInteger(process.ppid) && process.ppid > 1) {
      walkPid = process.ppid;
      continue;
    }
    try {
      const pp = spawnSync("ps", ["-o", "ppid=", "-p", String(walkPid)], { encoding: "utf8" });
      if (pp.status !== 0) break;
      const nextPid = Number.parseInt((pp.stdout ?? "").trim(), 10);
      if (!Number.isInteger(nextPid) || nextPid <= 1 || nextPid === walkPid) break;
      walkPid = nextPid;
    } catch {
      break;
    }
  }
  const ownerNum = Number.parseInt(process.env.PI_TERMINAL_OWNER_PID ?? "", 10);
  if (Number.isInteger(ownerNum) && ownerNum > 1 && !candidatePids.includes(ownerNum)) {
    candidatePids.push(ownerNum);
  }
  for (const pid of candidatePids) {
    const recPath = join(sessionsDir, `pid-${pid}.env`);
    if (!livePidEntries.has(`pid-${pid}.env`)) continue;
    const rec = parseOverrideEnvFile(recPath);
    if (!rec?.posture || !rec.pidIdentity) {
      try { unlinkSync(recPath); } catch {}
      continue;
    }
    const liveBirth = readPidBirth(pid);
    if (!liveBirth || liveBirth !== rec.pidIdentity) {
      try { unlinkSync(recPath); } catch {}
      continue;
    }
    return rec.posture;
  }
  return undefined;
}

export function resolveFirstmatePosture(
  root: string,
  home?: string,
  stateOverride?: string,
  sessionId?: string,
  configOverride?: string,
): ResolvedFirstmatePosture {
  const paths = resolveFirstmateEffectivePaths(root, home, stateOverride, configOverride);
  if (process.env.FM_TASK_ID) {
    return { posture: "inert", source: "task-worker", ...paths };
  }

  const sessionMatch = matchSessionOverride(join(paths.effectiveState, "posture-sessions"), sessionId);
  if (sessionMatch) {
    return { posture: sessionMatch, source: "session-override", ...paths };
  }

  const envPosture = process.env.FM_POSTURE;
  if (envPosture) {
    if (isValidPostureMode(envPosture)) {
      return { posture: envPosture, source: "env", ...paths };
    }
    if (envPosture === "inert") {
      return { posture: "inert", source: "env", ...paths };
    }
    return { posture: "inert", source: "invalid-env", ...paths };
  }
  if (process.env.FM_SUPERVISOR === "1") {
    return { posture: "supervisor", source: "env", ...paths };
  }
  if (process.env.FM_NON_SUPERVISOR === "1" || Boolean(process.env.CLAUDE_BG_SESSION_CREDENTIAL)) {
    return { posture: "inert", source: "env", ...paths };
  }

  const rootCfg = readPostureConfigFile(join(paths.effectiveRoot, "config", "home-posture"));
  if (rootCfg.status === "valid") {
    return { posture: rootCfg.mode, source: "root-config", ...paths };
  }
  if (rootCfg.status === "invalid") {
    return { posture: "inert", source: "invalid-config", ...paths };
  }
  if (paths.effectiveHome !== paths.effectiveRoot) {
    const homeCfg = readPostureConfigFile(join(paths.effectiveHome, "config", "home-posture"));
    if (homeCfg.status === "valid") {
      return { posture: homeCfg.mode, source: "home-config", ...paths };
    }
    if (homeCfg.status === "invalid") {
      return { posture: "inert", source: "invalid-config", ...paths };
    }
  }

  if (isRegularNonSymlinkFile(join(paths.effectiveHome, ".fm-dev-checkout"))) {
    return { posture: "inert", source: "dev-checkout", ...paths };
  }

  const validRoot =
    existsSync(join(paths.effectiveRoot, "bin")) &&
    existsSync(paths.effectiveState);
  if (!validRoot) {
    return { posture: "inert", source: "default", ...paths };
  }
  if (isSecondmateHome(paths.effectiveHome) || isRegularNonSymlinkFile(join(paths.effectiveHome, ".fm-primary-home"))) {
    return { posture: "supervisor", source: "default", ...paths };
  }
  const checkDir = hasGitMarker(paths.effectiveHome) ? paths.effectiveHome : paths.effectiveRoot;
  if (
    isRegularNonSymlinkFile(join(checkDir, ".fm-dev-checkout")) ||
    (!isSecondmateHome(checkDir) && isLinkedGitWorktree(checkDir))
  ) {
    return { posture: "inert", source: "default", ...paths };
  }
  return { posture: "supervisor", source: "default", ...paths };
}

export function isSupervisorPosture(
  root: string,
  home?: string,
  stateOverride?: string,
  sessionId?: string,
): boolean {
  const resolved = resolveFirstmatePosture(root, home, stateOverride, sessionId);
  return resolved.posture === "supervisor" && existsSync(resolved.effectiveState);
}

// True strictly for silent background/helper markers that suppress all
// primary extension surfaces including session-start posture headers.
export function isInertNonSupervisorSession(): boolean {
  if (process.env.FM_POSTURE === "supervisor") return false;
  if (process.env.FM_POSTURE === "inert") return true;
  if (process.env.FM_SUPERVISOR === "1") return false;
  return process.env.FM_NON_SUPERVISOR === "1" || Boolean(process.env.CLAUDE_BG_SESSION_CREDENTIAL);
}

export function isNonSupervisorSession(): boolean {
  if (process.env.FM_POSTURE === "supervisor") return false;
  if (
    process.env.FM_POSTURE === "repair-slot" ||
    process.env.FM_POSTURE === "direct-dev" ||
    process.env.FM_POSTURE === "inert"
  ) {
    return true;
  }
  return isInertNonSupervisorSession();
}

export function firstmateShellInvocation(
  script: string,
  args: readonly string[],
): { command: string; args: string[] } {
  return process.platform === "win32"
    ? { command: "bash", args: [script, ...args] }
    : { command: script, args: [...args] };
}

// The one owner of how each command is invoked and how its exit status and
// stdout become an answer, shared by the synchronous and awaited callers
// below so the two can never drift.
function operationalInputArgs(
  command: OperationalInputCommand,
  kind?: FirstmateCurrentOperationalKind,
): string[] {
  return command === "encode" ? [command, kind ?? ""] : [command];
}

function operationalInputAnswer(
  command: OperationalInputCommand,
  status: number | null,
  stdout: string,
): string | undefined {
  if (status !== 0) return undefined;
  return command === "classify" ? stdout.replace(/\n$/, "") : stdout;
}

function runOperationalInputCommand(
  command: OperationalInputCommand,
  content: string,
  kind?: FirstmateCurrentOperationalKind,
): string | undefined {
  const invocation = firstmateShellInvocation(
    operationalInputScript,
    operationalInputArgs(command, kind),
  );
  try {
    const result = spawnSync(invocation.command, invocation.args, {
      encoding: "utf8",
      input: content,
      maxBuffer: 1024 * 1024,
    });
    return operationalInputAnswer(command, result.status, result.stdout ?? "");
  } catch {
    return undefined;
  }
}

function encodeFailure(kind: FirstmateCurrentOperationalKind): Error {
  return new Error(`could not encode Firstmate operational input kind ${kind}`);
}

export function encodeFirstmateOperationalInput(
  kind: FirstmateCurrentOperationalKind,
  content: string,
): string {
  const encoded = runOperationalInputCommand("encode", content, kind);
  if (encoded === undefined) throw encodeFailure(kind);
  return encoded;
}

// The supervision branch encodes on Pi's render thread while a captain
// outcome is being delivered, so that one caller must await the child rather
// than stop the TUI for it. It supplies the wait; everything that makes this
// an encode - the script, its argument shape, and how its exit status and
// stdout become an answer - stays owned here, so the two forms cannot drift.
// The runner is a parameter rather than an import so that every extension
// already carrying this module does not also have to carry a spawn helper it
// never calls.
export type OperationalInputRunner = (
  command: string,
  args: readonly string[],
  options: { input: string },
) => Promise<{ status: number | null; stdout: string }>;

export async function encodeFirstmateOperationalInputWith(
  run: OperationalInputRunner,
  kind: FirstmateCurrentOperationalKind,
  content: string,
): Promise<string> {
  const invocation = firstmateShellInvocation(
    operationalInputScript,
    operationalInputArgs("encode", kind),
  );
  const result = await run(invocation.command, invocation.args, { input: content });
  const encoded = operationalInputAnswer("encode", result.status, result.stdout);
  if (encoded === undefined) throw encodeFailure(kind);
  return encoded;
}

export function classifyFirstmateOperationalText(content: string): string | undefined {
  return runOperationalInputCommand("classify", content);
}

export function classifyFirstmateCurrentOperationalText(
  content: string,
): string | undefined {
  return runOperationalInputCommand("kind", content);
}

// The only legacy operational shape Calm presentation hides on top of the current
// typed kinds. The broader `classify` legacy set stays out: its bare forms are text a
// captain can type, so hiding them would hide real input.
const LEGACY_CALM_OPERATIONAL_PREFIX = "\u2063Supervisor escalate (";

// Single owner of "may Calm presentation hide this exact input?", shared by the
// transcript-row and queued-row adapters so the two can never disagree about a message.
// Text without the U+2063 marker answers here without spawning the classifier.
export function isFirstmateOperationalPresentationText(text: string): boolean {
  if (!text.includes("\u2063")) return false;
  return (
    classifyFirstmateCurrentOperationalText(text) !== undefined ||
    text.startsWith(LEGACY_CALM_OPERATIONAL_PREFIX)
  );
}
