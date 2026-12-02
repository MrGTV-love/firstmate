#!/bin/bash
# A/B: the scan at the target commit against the scan at base 751aac4ef.
# Usage: ab-scan.sh <worktree-root>
set -u
root=$1
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
. "$root/bin/fm-backend.sh"
# The scan of the base commit, word for word, under a second name.
old_meta_for_window() {
  local target=$1 state=$2 meta window terminal
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    window=$(fm_meta_get "$meta" window)
    terminal=$(fm_meta_get "$meta" terminal)
    { [ -n "$window" ] && [ "$window" = "$target" ]; } || { [ -n "$terminal" ] && [ "$terminal" = "$target" ]; } || continue
    printf '%s' "$meta"
    return 0
  done
  return 1
}
S=$T/state; mkdir -p "$S" "$T/empty"
printf 'window=fm:a1\nkind=ship\n' > "$S/a1.meta"
printf 'kind=ship\nterminal=term-9\n' > "$S/a2.meta"                 # terminal only
printf 'window=dup\n' > "$S/b1.meta"; printf 'window=dup\n' > "$S/b2.meta"   # two matches
printf 'kind=ship\n' > "$S/c1.meta"                                   # no window key
printf 'window=\nterminal=\n' > "$S/c2.meta"                          # empty values
printf 'window=has space=eq\n' > "$S/d1.meta"
printf 'window=crlf\r\n' > "$S/d2.meta"
printf 'window=first\nwindow=last\n' > "$S/e1.meta"                   # duplicate key
printf 'window=notrail' > "$S/e2.meta"                                # no final newline
printf 'window=x\nterminal=both-t\n' > "$S/f1.meta"
printf 'window=* glob [a]\n' > "$S/g1.meta"
: > "$S/h1.meta"                                                      # empty file
mkdir "$S/i1.meta"                                                    # a directory
bad=0
check() {
  local t=$1 dir=$2 o n orc nrc
  o=$(old_meta_for_window "$t" "$dir"); orc=$?
  n=$(fm_backend_meta_for_window "$t" "$dir"); nrc=$?
  if [ "$o" = "$n" ] && [ "$orc" = "$nrc" ]; then r=same; else r=DIFFERENT; bad=1; fi
  printf '%-9s target=%-18q old=[%s rc=%s] new=[%s rc=%s]\n' "$r" "$t" "${o##*/}" "$orc" "${n##*/}" "$nrc"
}
for t in fm:a1 term-9 dup nope '' 'has space=eq' crlf $'crlf\r' first last notrail x both-t '* glob [a]' 'fm:a'; do check "$t" "$S"; done
check fm:a1 "$T/empty"; check fm:a1 "$T/absent"
# Process count: subshell entries seen by an inherited DEBUG trap (the counter of
# tests/fm-supervision-fork-budget.test.sh), for a target that sorts last.
# The counting subshell itself is one entry; the script subtracts it.
count() {  # <fn> <n>
  local fn=$1 n=$2 d=$T/n$2 i=0 log=$T/log
  mkdir -p "$d"
  while [ $i -lt "$n" ]; do i=$((i+1)); printf 'window=w%03d\nterminal=t%03d\n' $i $i > "$d/$(printf r%03d $i).meta"; done
  local tgt; tgt=$(printf w%03d "$n")   # made before the counter starts
  : > "$log"
  ( set -T; _P=0; trap '_d=$BASH_SUBSHELL; [ "$_d" -le "$_P" ] || printf x >> "$log"; _P=$_d' DEBUG
    $fn "$tgt" "$d" > "$T/out"; trap - DEBUG )
  printf '%s records=%s answer=%s process_starts=%s\n' "$fn" "$n" "$(basename "$(cat "$T/out")")" "$(($(wc -c < "$log") - 1))"
}
for n in 10 25 40; do count old_meta_for_window $n; count fm_backend_meta_for_window $n; done
echo "bash $BASH_VERSION  mismatches=$bad"
exit $bad
