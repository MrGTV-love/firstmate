import fs from "node:fs";
const lib = "/tmp/ghexpr.WiOz/node_modules";
const { Lexer, Parser, Evaluator, data } = await import(`${lib}/@actions/expressions/dist/index.js`);
const YAML = (await import(`${lib}/yaml/dist/index.js`)).default;
const wf = YAML.parse(fs.readFileSync(process.argv[2], "utf8"));
const REPO = "MrGTV-love/firstmate";
const S = (v) => v === null ? new data.Null() : new data.StringData(v);
function ctx(event, headRepo, runnerVar, includeVar) {
  const vars = new data.Dictionary();
  if (includeVar) vars.add("FM_LINUX_RUNNER", S(runnerVar));
  const github = new data.Dictionary();
  github.add("event_name", S(event));
  github.add("repository", S(REPO));
  const ev = new data.Dictionary();
  if (event === "pull_request") {
    const pr = new data.Dictionary(); const head = new data.Dictionary();
    if (headRepo === null) head.add("repo", new data.Null());
    else { const r = new data.Dictionary(); r.add("full_name", S(headRepo)); head.add("repo", r); }
    pr.add("head", head); ev.add("pull_request", pr);
  }
  github.add("event", ev);
  const c = new data.Dictionary(); c.add("github", github); c.add("vars", vars); return c;
}
function evalRunsOn(raw, c) {
  const s = String(raw).trim();
  const m = s.match(/^\$\{\{([\s\S]*)\}\}$/);
  if (!m) return s;
  const lex = new Lexer(m[1]).lex();
  const ast = new Parser(lex.tokens, ["github", "vars"], []).parse();
  const r = new Evaluator(ast, c).evaluate();
  return r.coerceString();
}
const heavy = ["lint-pr","tests-pr-changed","lint","cpu-pass-concurrency","tests-portable-parallel-1","tests-portable-parallel-2","tests-portable-family-parallel","tests-portable-serial","tests-herdr"];
const scenarios = [
  ["push, var=fm-linux", "push", undefined, "fm-linux", true, "fm-linux"],
  ["push, var unset (absent)", "push", undefined, "", false, "ubuntu-latest"],
  ["push, var empty string", "push", undefined, "", true, "ubuntu-latest"],
  ["workflow_dispatch, var=fm-linux", "workflow_dispatch", undefined, "fm-linux", true, "fm-linux"],
  ["workflow_dispatch, var unset", "workflow_dispatch", undefined, "", false, "ubuntu-latest"],
  ["same-repo PR, var=fm-linux", "pull_request", REPO, "fm-linux", true, "fm-linux"],
  ["same-repo PR, var unset", "pull_request", REPO, "", false, "ubuntu-latest"],
  ["fork PR, var=fm-linux", "pull_request", "outsider/firstmate", "fm-linux", true, "ubuntu-latest"],
  ["fork PR named like repo but other owner, var=fm-linux", "pull_request", "mrgtv-love-evil/firstmate", "fm-linux", true, "ubuntu-latest"],
  ["deleted-fork PR (head.repo null), var=fm-linux", "pull_request", null, "fm-linux", true, "ubuntu-latest"],
  ["deleted-fork PR, var unset", "pull_request", null, "", false, "ubuntu-latest"],
];
let fails = 0;
for (const [name, ev, head, v, inc, wantHeavy] of scenarios) {
  const row = {};
  for (const [job, def] of Object.entries(wf.jobs)) {
    const got = evalRunsOn(def["runs-on"], ctx(ev, head, v, inc));
    const want = heavy.includes(job) ? wantHeavy : (job === "macos-stock-bash" ? "macos-latest" : "ubuntu-latest");
    row[job] = got;
    if (got !== want) { fails++; console.log(`FAIL ${name}: ${job} -> ${got} (want ${want})`); }
  }
  const h = [...new Set(heavy.map(j => row[j]))].join(","), f = [...new Set(Object.keys(row).filter(j => !heavy.includes(j)).map(j => `${j}=${row[j]}`))].join(" ");
  console.log(`${fails ? "" : "ok  "}${name.padEnd(52)} heavy(9)=${h.padEnd(14)} fast: ${f}`);
}
console.log(`jobs=${Object.keys(wf.jobs).length} heavy=${heavy.filter(j => j in wf.jobs).length} failures=${fails}`);
process.exit(fails ? 1 : 0);
