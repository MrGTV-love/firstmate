#!/usr/bin/env bash
# Extracts the Setup step 2 check command from each real generated brief and runs it
# in disposable Git repositories, with a tripwire no-mistakes first on PATH.
# Usage: drive-check.sh <scratch>
set -u
S=$1; R="$S/repos"; FB="$S/fakebin"; RAN="$S/no-mistakes-ran"; SENT='https://gate.invalid/setup-sentinel.git'
rm -rf "$R" "$FB"; mkdir -p "$R" "$FB" "$S/scratch-home" "$R/not-a-repo"
printf '#!/bin/sh\n: > "%s"\nexit 1\n' "$RAN" > "$FB/no-mistakes"; chmod +x "$FB/no-mistakes"
for st in configured empty missing; do git init -q "$R/$st"; done
git -C "$R/configured" config remote.no-mistakes.url "$SENT"
git -C "$R/empty" config remote.no-mistakes.url ''
# other remote only: origin is set, the gate remote is not
git init -q "$R/origin-only"; git -C "$R/origin-only" config remote.origin.url "$SENT"
# linked worktrees (the brief says "from this worktree")
for st in configured missing; do
  git -C "$R/$st" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  git -C "$R/$st" worktree add -q --detach "$R/$st-linked-worktree"
done
# unreadable config
git init -q "$R/corrupt-config"; printf '[remote "no-mistakes"\n  url = broken\n' >> "$R/corrupt-config/.git/config"
printf '%-16s %-8s %-26s %-3s %-9s %-9s %-9s %s\n' brief shell repo-state rc decision out-bytes tripwire url-leak
for id in setup-default setup-gerrit setup-forgejo; do
  cmd=$(awk '$0 == "# Setup" { f = 1; next } f && /^# / { exit } f' "$S/home-head/data/$id/brief.md" | awk -F'`' '/^2\. / { print $2; exit }')
  [ "$id" = setup-default ] && printf 'EXTRACTED COMMAND: %s\n' "$cmd"
  for sh in bash zsh sh; do
    for st in configured configured-linked-worktree empty missing missing-linked-worktree origin-only corrupt-config not-a-repo; do
      rm -f "$RAN"
      out=$(cd "$R/$st" && env -u NO_MISTAKES_GATE HOME="$S/scratch-home" NO_MISTAKES_HOME="$S/scratch-home" \
        GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CEILING_DIRECTORIES="$R" PATH="$FB:$PATH" "$sh" -c "$cmd" 2>&1 </dev/null); rc=$?
      [ "$rc" -eq 0 ] && d=continue || d=STOP
      [ -e "$RAN" ] && t=TRIPPED || t=clean
      case "$out" in *"$SENT"*) l=LEAK ;; *) l=no ;; esac
      printf '%-16s %-8s %-26s %-3s %-9s %-9s %-9s %s\n' "$id" "$sh" "$st" "$rc" "$d" "${#out}" "$t" "$l"
    done
  done
done
echo "state files created under scratch HOME / NO_MISTAKES_HOME by the check:"
find "$S/scratch-home" -mindepth 1 | sed "s#$S#SCRATCH#" | grep . || echo "(none)"
