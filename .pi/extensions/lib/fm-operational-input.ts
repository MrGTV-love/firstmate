import { spawnSync } from "node:child_process";
import { closeSync, constants as fsConstants, existsSync, fstatSync, lstatSync, openSync, readdirSync, readFileSync, realpathSync, statSync, unlinkSync } from "node:fs";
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
    const st = lstatSync(join(dir, ".git"));
    return !st.isSymbolicLink() && (st.isDirectory() || st.isFile());
  } catch {
    return false;
  }
}

function isLinkedGitWorktree(dir: string): boolean {
  try {
    const st = lstatSync(join(dir, ".git"));
    return !st.isSymbolicLink() && st.isFile();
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

function readRegularFileNoFollow(
  filePath: string,
): { status: "ok"; text: string } | { status: "absent" | "invalid" } {
  let fd: number;
  try {
    fd = openSync(
      filePath,
      fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW ?? 0) | (fsConstants.O_NONBLOCK ?? 0),
    );
  } catch (err: unknown) {
    const code = (err as { code?: string } | undefined)?.code;
    return code === "ENOENT" ? { status: "absent" } : { status: "invalid" };
  }
  try {
    const st = fstatSync(fd);
    if (!st.isFile()) return { status: "invalid" };
    return { status: "ok", text: readFileSync(fd, "utf8") };
  } catch {
    return { status: "invalid" };
  } finally {
    try { closeSync(fd); } catch {}
  }
}

function readPostureConfigFile(
  filePath: string,
): { status: "valid"; mode: "supervisor" | "repair-slot" | "direct-dev" } | { status: "absent" | "invalid" } {
  const opened = readRegularFileNoFollow(filePath);
  if (opened.status !== "ok") return opened;
  let found: "supervisor" | "repair-slot" | "direct-dev" | undefined;
  for (const rawLine of opened.text.split(/\r?\n/)) {
    const token = rawLine.replace(/#.*$/, "").trim();
    if (!token) continue;
    if (found !== undefined || !isValidPostureMode(token)) {
      return { status: "invalid" };
    }
    found = token;
  }
  return found !== undefined ? { status: "valid", mode: found } : { status: "absent" };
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
  const opened = readRegularFileNoFollow(filePath);
  if (opened.status !== "ok") return undefined;
  let posture: "supervisor" | "repair-slot" | "direct-dev" | undefined;
  let pidIdentity: string | undefined;
  for (const line of opened.text.split(/\r?\n/)) {
    const eq = line.indexOf("=");
    if (eq <= 0) continue;
    const key = line.slice(0, eq);
    const val = line.slice(eq + 1);
    if (key === "posture" && isValidPostureMode(val)) posture = val;
    if (key === "pid_identity") pidIdentity = val;
  }
  return posture ? { posture, pidIdentity } : undefined;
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
  if (canonHome && canonHome !== canonRoot && hasGitMarker(canonHome)) {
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

const HARNESS_NAMES = ["claude", "codex", "opencode", "grok", "kimi", "pi-signed", "pi", "omp", "dsh", "dsh-tui", "agy", "antigravity", "cursor", "cursor-agent"] as const;
const INTERP_VALUE_FLAGS: Record<string, true> = {
  "-r": true, "--require": true, "--import": true, "--loader": true, "--experimental-loader": true,
  "-C": true, "--conditions": true, "--env-file": true, "--env-file-if-exists": true,
  "--watch-path": true, "--title": true, "--redirect-warnings": true, "--diagnostic-dir": true,
  "--heapsnapshot-signal": true, "--icu-data-dir": true, "--openssl-config": true,
  "--tls-cipher-list": true, "--cpu-prof-dir": true, "--cpu-prof-name": true, "--cpu-prof-interval": true,
  "--heap-prof-dir": true, "--heap-prof-name": true, "--heap-prof-interval": true, "--config": true, "--cwd": true,
};
const INTERP_INLINE_FLAGS: Record<string, true> = { "-e": true, "--eval": true, "-p": true, "--print": true, "-c": true };

function normalizeHarnessFamily(n: string): string {
  return n === "pi-signed" ? "pi" : n === "dsh-tui" ? "dsh" : n === "antigravity" ? "agy" : n === "cursor-agent" ? "cursor" : n;
}

function isInterpreterName(candidate: string): boolean {
  const base = (candidate.trim().split("/").pop() ?? "").replace(/^-/, "").toLowerCase();
  return /^(?:node|nodejs|bun|python|python3(?:\.\d+)?)$/.test(base);
}

function isRegularFileFollow(filePath: string): boolean {
  try {
    return statSync(filePath).isFile();
  } catch {
    return false;
  }
}

function classifyHarnessPath(rawPath: string): string {
  const lp = rawPath.trim().toLowerCase();
  if (!lp) return "";
  const wrapped = `/${lp}/`;
  if (wrapped.includes("/@oh-my-pi/pi-coding-agent/")) return "omp";
  if (wrapped.includes("/@earendil-works/pi-coding-agent/") || wrapped.includes("/pi-coding-agent/")) return "pi";
  if (wrapped.includes("/@deepseek-ai/dsh/")) return "dsh";
  if (wrapped.includes("/cursor-agent/")) return "cursor";
  const base = (lp.split("/").pop() ?? "").replace(/^-/, "");
  for (const name of HARNESS_NAMES) {
    if (base === name) return normalizeHarnessFamily(name);
  }
  const segs = lp.split("/");
  for (const name of HARNESS_NAMES) {
    if (segs.includes(name)) return normalizeHarnessFamily(name);
  }
  return "";
}

function readProcCmdlineArgv(pid: number): string[] | undefined {
  if (!Number.isInteger(pid) || pid <= 1) return undefined;
  const procRoot = process.env.FM_PROC_ROOT_OVERRIDE || "/proc";
  try {
    const raw = readFileSync(join(procRoot, String(pid), "cmdline"), "utf8");
    const trimmed = raw.replace(/\0+$/, "");
    if (!trimmed) return undefined;
    const parts = trimmed.split("\0");
    return parts.length > 0 && parts[0] ? parts : undefined;
  } catch {
    return undefined;
  }
}

function consumePsPathSpan(words: readonly string[], start: number): { token: string; next: number } {
  const maxEnd = Math.min(words.length - 1, start + 15);
  for (let end = maxEnd; end >= start; end -= 1) {
    const cand = words.slice(start, end + 1).join(" ");
    if (isRegularFileFollow(cand)) return { token: cand, next: end + 1 };
  }
  for (let end = start; end <= maxEnd; end += 1) {
    const wEnd = words[end] ?? "";
    if (end > start && wEnd.startsWith("-")) break;
    const cand = words.slice(start, end + 1).join(" ");
    if (classifyHarnessPath(cand)) return { token: cand, next: end + 1 };
    if (/\.(?:[cm]?[jt]s|py)$/i.test(wEnd)) break;
  }
  return { token: words[start] ?? "", next: start + 1 };
}

function extractProcessTokens(comm: string, args: string, pid?: number): { argv0: string; arg1: string; script: string } {
  const exact = pid !== undefined ? readProcCmdlineArgv(pid) : undefined;
  if (exact) {
    const argv0 = exact[0] ?? "";
    const arg1 = exact[1] ?? "";
    let script = "";
    if (isInterpreterName(argv0) || isInterpreterName(comm)) {
      let endOpts = false;
      for (let i = 1; i < exact.length; i += 1) {
        const tok = exact[i] ?? "";
        if (!endOpts) {
          if (tok === "--") { endOpts = true; continue; }
          if (Object.hasOwn(INTERP_INLINE_FLAGS, tok)) break;
          if (Object.hasOwn(INTERP_VALUE_FLAGS, tok)) { i += 1; continue; }
          if (tok.startsWith("-")) continue;
        }
        script = tok;
        break;
      }
    }
    return { argv0, arg1, script };
  }
  const words = args.trim().split(/\s+/).filter(Boolean);
  if (words.length === 0) return { argv0: "", arg1: "", script: "" };
  let argv0 = words[0] ?? "";
  let idx = 1;
  if (argv0.includes("/") || argv0.startsWith(".")) {
    const span0 = consumePsPathSpan(words, 0);
    argv0 = span0.token;
    idx = span0.next;
  }
  const arg1 = words[idx] ?? "";
  let script = "";
  if (isInterpreterName(argv0) || isInterpreterName(comm)) {
    let endOpts = false;
    while (idx < words.length) {
      const tok = words[idx] ?? "";
      if (!endOpts) {
        if (tok === "--") { endOpts = true; idx += 1; continue; }
        if (Object.hasOwn(INTERP_INLINE_FLAGS, tok)) break;
        if (Object.hasOwn(INTERP_VALUE_FLAGS, tok)) {
          idx += 1;
          if (idx >= words.length) break;
          idx = consumePsPathSpan(words, idx).next;
          continue;
        }
        if (tok.startsWith("--") && tok.includes("=")) {
          const eqVal = tok.slice(tok.indexOf("=") + 1);
          if ((eqVal.includes("/") || eqVal.startsWith(".")) && !isRegularFileFollow(eqVal)) {
            const maxEnd = Math.min(words.length - 1, idx + 15);
            let advanced = false;
            for (let end = maxEnd; end > idx; end -= 1) {
              const cand = `${eqVal} ${words.slice(idx + 1, end + 1).join(" ")}`;
              if (isRegularFileFollow(cand)) { idx = end + 1; advanced = true; break; }
            }
            if (advanced) continue;
          }
          idx += 1;
          continue;
        }
        if (tok.startsWith("-")) { idx += 1; continue; }
      }
      script = consumePsPathSpan(words, idx).token;
      break;
    }
  }
  return { argv0, arg1, script };
}

function classifyProcessHarness(comm: string, args: string, pid?: number): string {
  const { argv0, arg1, script } = extractProcessTokens(comm, args, pid);
  if (arg1.startsWith("__omp_worker_") || /(?:^|\s)\S+\s+__omp_worker_/.test(args)) return "__worker__";
  if (script) {
    const fromScript = classifyHarnessPath(script);
    if (fromScript) return fromScript;
  }
  if (!isInterpreterName(argv0) && !isInterpreterName(comm)) {
    return classifyHarnessPath(argv0) || classifyHarnessPath(comm);
  }
  return "";
}

function readPsField(field: "ppid" | "comm" | "args", pid: number): string {
  try {
    const res = spawnSync("ps", ["-o", `${field}=`, "-p", String(pid)], { encoding: "utf8" });
    return res.status === 0 ? (res.stdout ?? "").trim() : "";
  } catch {
    return "";
  }
}

function collectSessionLineage(maxHops = 16): { pids: number[]; harness: string } {
  const pids: number[] = [];
  let firstHarness = "";
  let walkPid = process.pid;
  for (let hop = 0; hop < maxHops && Number.isInteger(walkPid) && walkPid > 1; hop += 1) {
    if (pids.includes(walkPid)) break;
    const ppidRaw = readPsField("ppid", walkPid);
    const commRaw = readPsField("comm", walkPid);
    const argsRaw = readPsField("args", walkPid);
    if (!ppidRaw && !commRaw && !argsRaw) {
      if (hop === 0) pids.push(walkPid);
      break;
    }
    const nextPid = Number.parseInt(ppidRaw, 10);
    const fam = classifyProcessHarness(commRaw, argsRaw, walkPid);
    if (fam === "__worker__") break;
    if (fam) {
      if (!firstHarness) {
        firstHarness = fam;
      } else if (fam !== firstHarness) {
        break;
      }
      pids.push(walkPid);
    } else {
      if (firstHarness) break;
      pids.push(walkPid);
    }
    if (!Number.isInteger(nextPid) || nextPid <= 1 || nextPid === walkPid) break;
    walkPid = nextPid;
  }
  return { pids, harness: firstHarness };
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

  const validPidRecords = new Map<number, "supervisor" | "repair-slot" | "direct-dev">();
  let hasConvEntries = false;
  for (const name of entries) {
    const full = join(sessionsDir, name);
    if (name.startsWith("conv-") && name.endsWith(".env")) {
      try {
        if (lstatSync(full).isSymbolicLink()) {
          unlinkSync(full);
          continue;
        }
      } catch {
        continue;
      }
      hasConvEntries = true;
      continue;
    }
    if (!name.startsWith("pid-") || !name.endsWith(".env")) continue;
    const numStr = name.slice(4, -4);
    const pidNum = /^\d+$/.test(numStr) ? Number.parseInt(numStr, 10) : NaN;
    if (!Number.isInteger(pidNum) || pidNum <= 1 || !isPidAlive(pidNum)) {
      try { unlinkSync(full); } catch {}
      continue;
    }
    const rec = parseOverrideEnvFile(full);
    if (!rec?.posture || !rec.pidIdentity) {
      try { unlinkSync(full); } catch {}
      continue;
    }
    const liveBirth = readPidBirth(pidNum);
    if (!liveBirth || liveBirth !== rec.pidIdentity) {
      try { unlinkSync(full); } catch {}
      continue;
    }
    validPidRecords.set(pidNum, rec.posture);
  }

  if (sessionId && hasConvEntries) {
    const safe = safeSessionKey(sessionId);
    if (safe) {
      const rec = parseOverrideEnvFile(join(sessionsDir, `conv-${safe}.env`));
      if (rec?.posture) return rec.posture;
    }
  }

  if (!hasConvEntries && validPidRecords.size === 0) return undefined;

  const lineage = collectSessionLineage(16);

  if (hasConvEntries) {
    const trustedEnvIds: string[] = [];
    const claudeSid = process.env.CLAUDE_CODE_SESSION_ID;
    const claudePid = Number.parseInt(process.env.CLAUDE_PID ?? "", 10);
    if (
      claudeSid &&
      (lineage.harness === "" || lineage.harness === "claude") &&
      Number.isInteger(claudePid) &&
      lineage.pids.includes(claudePid)
    ) {
      trustedEnvIds.push(claudeSid);
    }
    const envPiSid = process.env.PI_SESSION_ID;
    const ownerPid = Number.parseInt(process.env.PI_TERMINAL_OWNER_PID ?? "", 10);
    if (
      envPiSid &&
      (lineage.harness === "" || lineage.harness === "pi" || lineage.harness === "omp") &&
      Number.isInteger(ownerPid) &&
      lineage.pids.includes(ownerPid)
    ) {
      trustedEnvIds.push(envPiSid);
    }
    for (const cid of trustedEnvIds) {
      const safe = safeSessionKey(cid);
      if (!safe) continue;
      const rec = parseOverrideEnvFile(join(sessionsDir, `conv-${safe}.env`));
      if (rec?.posture) return rec.posture;
    }
  }

  if (validPidRecords.size === 0) return undefined;
  for (const pid of lineage.pids) {
    const matched = validPidRecords.get(pid);
    if (matched) return matched;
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
    existsSync(join(paths.effectiveRoot, "AGENTS.md")) &&
    existsSync(join(paths.effectiveRoot, "bin")) &&
    existsSync(paths.effectiveState);
  if (!validRoot) {
    return { posture: "inert", source: "default", ...paths };
  }
  if (isSecondmateHome(paths.effectiveHome) || isRegularNonSymlinkFile(join(paths.effectiveHome, ".fm-primary-home"))) {
    return { posture: "supervisor", source: "default", ...paths };
  }
  let checkDir = "";
  if (hasGitMarker(paths.effectiveHome)) {
    checkDir = paths.effectiveHome;
  } else if (paths.effectiveHome !== paths.effectiveRoot) {
    if (isSecondmateHome(paths.effectiveRoot) || isRegularNonSymlinkFile(join(paths.effectiveRoot, ".fm-primary-home"))) {
      return { posture: "supervisor", source: "default", ...paths };
    }
    if (hasGitMarker(paths.effectiveRoot)) {
      checkDir = paths.effectiveRoot;
    }
  }
  if (
    !checkDir ||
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
  if (!existsSync(resolved.effectiveState)) return false;
  if (resolved.posture === "supervisor") return true;
  return resolved.posture === "inert" && resolved.source === "default" && !existsSync(join(canonicalizeDir(root), "AGENTS.md"));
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
