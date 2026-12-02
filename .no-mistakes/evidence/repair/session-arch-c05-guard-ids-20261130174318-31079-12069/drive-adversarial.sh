#!/usr/bin/env bash
# Drives bin/fm_guard_audit.py (real CLI) against a disposable git copy of the change.
# Usage: drive-adversarial.sh <lab-root>
set -u
LAB=$1
export PYTHONDONTWRITEBYTECODE=1
OUT=$(mktemp -d /tmp/fm-c05-out.XXXXXX)
OUTSIDE=$OUT/outside.sh
cd "$LAB" || exit 2
GIT="git -c user.email=t@example.invalid -c user.name=t"
PASS=0; FAIL=0
reset_lab() { git reset -q --hard base; git clean -qfdx; }
audit() { python3 bin/fm_guard_audit.py "$@" 2>&1; }
verdict() { # <name> <ok:0|1>
  if [ "$2" -eq 0 ]; then PASS=$((PASS+1)); echo "RESULT pass: $1"; else FAIL=$((FAIL+1)); echo "RESULT FAIL: $1"; fi
  echo
}
setsites() { # <guard-id> <json sites list>
  python3 - "$1" "$2" <<'PY'
import json,sys
p='docs/guards/registry.json'; r=json.load(open(p))
for g in r['guards']:
    if g['id']==sys.argv[1]: g['sites']=json.loads(sys.argv[2])
open(p,'w').write(json.dumps(r,indent=2)+'\n')
PY
}
addsite() {
  python3 - "$1" "$2" <<'PY'
import json,sys
p='docs/guards/registry.json'; r=json.load(open(p))
for g in r['guards']:
    if g['id']==sys.argv[1]: g['sites'].append(json.loads(sys.argv[2]))
open(p,'w').write(json.dumps(r,indent=2)+'\n')
PY
}

echo "== S0 baseline: untouched copy is green"
reset_lab; o=$(audit --mode enforce --counts); rc=$?; echo "$o" | tail -1; echo "exit=$rc"
verdict "baseline enforce exit 0" $rc

# ---------- path containment ----------
printf '#!/usr/bin/env bash\nlocaltoken SECRET-LINE-PAYLOAD-123\n' > "$OUTSIDE"
for form in absolute dotdot symlink; do
  reset_lab
  case $form in
    absolute) f=$OUTSIDE ;;
    dotdot) f=$(python3 -c "import os,sys;print(os.path.relpath(sys.argv[1],sys.argv[2]))" "$OUTSIDE" "$LAB") ;;
    symlink) ln -s "$OUTSIDE" bin/zz-link.sh; f=bin/zz-link.sh ;;
  esac
  echo "== S1-$form: guard whose ONLY site is outside the repo ($f)"
  setsites merge-local-ff-only "[{\"file\": \"$f\", \"match\": \"localtoken\"}]"
  o=$(audit --mode enforce); rc=$?
  echo "$o" | grep -i "merge-local-ff-only\|AUDIT_SUMMARY"; echo "exit=$rc"
  j=$(audit --mode enforce --json)
  leak=0; printf '%s' "$j$o" | grep -q "SECRET-LINE-PAYLOAD-123" && leak=1
  echo "outside line text leaked into output: $leak"
  ok=1; [ $rc -ne 0 ] && echo "$o" | grep -q "E1.*merge-local-ff-only\|merge-local-ff-only.*E1" && [ $leak -eq 0 ] && ok=0
  verdict "containment/$form: E1 fails, no leak" $ok
done

echo "== S2: --auto-tag-sites must not rewrite a file outside the repo"
reset_lab
before=$(shasum "$OUTSIDE" | cut -d' ' -f1)
addsite merge-local-ff-only "{\"file\": \"$OUTSIDE\", \"match\": \"localtoken\"}"
o=$(audit --auto-tag-sites); rc=$?; echo "$o" | tail -3; echo "exit=$rc"
after=$(shasum "$OUTSIDE" | cut -d' ' -f1)
echo "outside sha before=$before after=$after"
ok=1; [ "$before" = "$after" ] && ok=0
verdict "auto-tag leaves outside file untouched" $ok

# ---------- E1: removing a refusal ----------
echo "== S3: delete the claude-api-billing relaunch refusal in bin/fm-control.sh"
reset_lab
python3 - <<'PY'
p='bin/fm-control.sh'; s=open(p).read()
needle='|| die "refused before stopping $ID: an Anthropic credential would reach the replacement worker"'
assert needle in s
open(p,'w').write(s.replace(needle,'|| true'))
PY
o=$(audit --mode enforce); rc=$?; echo "$o" | grep "claude-api-billing\|AUDIT_SUMMARY"; echo "exit=$rc"
ok=1; [ $rc -ne 0 ] && echo "$o" | grep -q "E1.*claude-api-billing" && ok=0
verdict "removed relaunch refusal fails E1" $ok

echo "== S4: migrate with --auto-tag-sites, then delete the relaunch refusal and its tag"
reset_lab
o=$(audit --auto-tag-sites); rc=$?; echo "$o" | tail -2; echo "autotag exit=$rc"
o=$(audit --mode enforce --counts); rc0=$?; echo "$o" | tail -1; echo "post-migration enforce exit=$rc0"
echo "registry sites kept for claude-api-billing: $(python3 -c "
import json;print(len([g for g in json.load(open('docs/guards/registry.json'))['guards'] if g['id']=='claude-api-billing'][0].get('sites') or []))")"
echo "files rewritten by migration: $(git status --porcelain | wc -l | tr -d ' ')"
python3 - <<'PY'
import re
p='bin/fm-control.sh'; lines=open(p).read().split('\n'); out=[]; n=0
for l in lines:
    if 'an Anthropic credential would reach the replacement worker' in l:
        l=re.sub(r'\|\| die "refused before stopping.*', '|| true', l); n+=1
    if 'fm-guard: claude-api-billing' in l:
        n+=1; continue
    out.append(l)
open(p,'w').write('\n'.join(out)); print('edited lines', n)
PY
o=$(audit --mode enforce); rc=$?; echo "$o" | grep "claude-api-billing\|AUDIT_SUMMARY"; echo "exit=$rc"
ok=1; [ $rc0 -eq 0 ] && [ $rc -ne 0 ] && echo "$o" | grep -q "E1.*claude-api-billing" && ok=0
verdict "post-migration: removed relaunch refusal still fails E1" $ok

# ---------- E2 ----------
echo "== S5: real refusal calls with an unregistered ID (shell, python, js)"
reset_lab
printf '#!/usr/bin/env bash\n. "$(dirname "$0")/fm-refuse-lib.sh"\nfm_refuse zz-unknown-shell "blocked"\n' > bin/zz-new.sh
printf '#!/usr/bin/env python3\nfrom fm_refuse import fm_refuse\nfm_refuse("zz-unknown-py", "blocked")\n' > bin/zz_new.py
printf 'import { fmRefuse } from "./fm_refuse.mjs";\nfmRefuse("zz-unknown-js", "blocked");\n' > bin/zz-new.mjs
chmod +x bin/zz-new.sh bin/zz_new.py
o=$(audit --mode enforce); rc=$?; echo "$o" | grep "zz-unknown\|AUDIT_SUMMARY"; echo "exit=$rc"
ok=1; [ $rc -ne 0 ] && for l in shell py js; do echo "$o" | grep -q "E2.*zz-unknown-$l" || ok=2; done; [ $ok -eq 1 ] && ok=0
verdict "unregistered IDs fail E2 in all three languages" $ok

echo "== S6: the same IDs only inside string data are NOT sites"
reset_lab
cat > bin/zz-data.sh <<'SH'
#!/usr/bin/env bash
help='usage text
# fm-guard: zz-unknown-tag
more text'
printf '%s\n' "$help"
SH
printf 'const example = %s;\nconsole.log(example);\n' "'call fmRefuse(\"zz-unknown-js\", \"x\")'" > bin/zz-data.mjs
chmod +x bin/zz-data.sh
o=$(audit --mode enforce); rc=$?; echo "$o" | grep "zz-unknown\|AUDIT_SUMMARY"; echo "exit=$rc"
ok=1; [ $rc -eq 0 ] && ! echo "$o" | grep -q "zz-unknown" && ok=0
verdict "string data produces no E2 finding" $ok

echo "== S7: a tag in a shell string cannot be a guard's only site"
reset_lab
setsites merge-local-ff-only "[]"
python3 - <<'PY'
import json
p='docs/guards/registry.json'; r=json.load(open(p))
for g in r['guards']:
    if g['id']=='merge-local-ff-only': g.pop('sites',None)
open(p,'w').write(json.dumps(r,indent=2)+'\n')
PY
cat > bin/zz-data.sh <<'SH'
#!/usr/bin/env bash
help='usage text
# fm-guard: merge-local-ff-only
more text'
printf '%s\n' "$help"
SH
chmod +x bin/zz-data.sh
o=$(audit --mode enforce); rc=$?; echo "$o" | grep "merge-local-ff-only\|AUDIT_SUMMARY"; echo "exit=$rc"
ok=1; [ $rc -ne 0 ] && echo "$o" | grep -q "E1.*merge-local-ff-only" && ok=0
verdict "tag in string data does not satisfy E1" $ok
echo "-- control: the same tag as a real comment satisfies E1"
printf '#!/usr/bin/env bash\n# fm-guard: merge-local-ff-only\nexit 1\n' > bin/zz-data.sh
o=$(audit --mode enforce); rc=$?; echo "$o" | grep "merge-local-ff-only\|AUDIT_SUMMARY"; echo "exit=$rc"
ok=1; ! echo "$o" | grep -q "E1.*merge-local-ff-only" && ok=0
verdict "real tag comment satisfies E1 (control)" $ok

# ---------- S5 allowlist ----------
for shape in '[null]' 'null' 'MISSING'; do
  echo "== S8: malformed allowlist allowed=$shape"
  reset_lab
  python3 - "$shape" <<'PY'
import json,sys
p='docs/guards/lint-allowlist.json'; d=json.load(open(p))
if sys.argv[1]=='MISSING': d.pop('allowed')
else: d['allowed']=json.loads(sys.argv[1])
open(p,'w').write(json.dumps(d,indent=2)+'\n')
PY
  $GIT commit -qam "malformed allowlist $shape"
  o1=$(audit --mode enforce); rc1=$?; echo "$o1" | grep "S5\|AUDIT_SUMMARY"; echo "enforce exit=$rc1"
  o2=$(audit --mode new-or-touched --base base); rc2=$?; echo "$o2" | grep "S5\|AUDIT_SUMMARY"; echo "new-or-touched exit=$rc2"
  ok=1; [ $rc1 -ne 0 ] && [ $rc2 -ne 0 ] && echo "$o1" | grep -q S5 && echo "$o2" | grep -q S5 && ok=0
  verdict "malformed allowlist ($shape) fails S5 in both modes" $ok
done

echo "== S9: allowlist growth against base is refused in new-or-touched"
reset_lab
python3 - <<'PY'
import json
p='docs/guards/registry.json'; r=json.load(open(p))
for g in r['guards']:
    if g['id']=='merge-local-ff-only': g['sites']=[{"file":"bin/fm-pr-merge.sh","match":"zz-this-text-does-not-exist"}]
open(p,'w').write(json.dumps(r,indent=2)+'\n')
p='docs/guards/lint-allowlist.json'; d=json.load(open(p))
d['allowed']=[{"id":"merge-local-ff-only","rule":"E1"}]
open(p,'w').write(json.dumps(d,indent=2)+'\n')
PY
$GIT commit -qam "grow allowlist"
o=$(audit --mode new-or-touched --base base); rc=$?; echo "$o" | grep -v "^INFO"; echo "exit=$rc"
ok=1; [ $rc -ne 0 ] && ok=0
verdict "allowlist growth / waived E1 is refused" $ok

# ---------- X1 retired ----------
echo "== S10: a retired guard ID used in a new runtime script is reported as resurrected"
reset_lab
printf '#!/usr/bin/env bash\n. "$(dirname "$0")/fm-refuse-lib.sh"\nfm_refuse jev-posttool-advisory "blocked"\n' > bin/zz-new.sh; chmod +x bin/zz-new.sh
o=$(audit --mode enforce); rc=$?; echo "$o" | grep "jev-posttool-advisory\|AUDIT_SUMMARY"; echo "exit=$rc"
ok=1; [ $rc -ne 0 ] && echo "$o" | grep -q "resurrected=[1-9]" && ok=0
verdict "retired ID resurrection fails" $ok

reset_lab
rm -rf "$OUT"
echo "TOTAL pass=$PASS fail=$FAIL"
[ $FAIL -eq 0 ]
