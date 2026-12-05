#!/usr/bin/env bash
# fm-ci-install-tools.sh - install CI's pinned npm tools in one npm resolution.
#
# Every CI job that needs tasks-axi, Pi, or TypeScript installs it through this
# script, so the table below is the one owner of their versions. Each tool is an
# exact release, and npm resolves every transitive dependency as of the table's
# cutoff instant (npm install --before). Pinning the tools alone is not enough:
# their dependencies declare ranges, so a job could still request a transitive
# version published seconds earlier, before the registry mirror served it, and
# fail with ETARGET. The cutoff keeps every resolution behind versions the
# mirror already holds.
#
# The whole table is validated before npm runs: a version that is not an exact
# x.y.z release, a missing or malformed cutoff, or an unknown tool is refused
# with exit 2. An npm failure exits with npm's status.
#
# Moving a pin: set the version to `npm view <package> version`, then move the
# cutoff to a UTC instant after every pinned release (`npm view <package> time`)
# and already in the past.
#
# Usage:
#   fm-ci-install-tools.sh <tool>...    tool: tasks-axi, pi, typescript
#
# FM_CI_TOOL_PINS_FILE, when set, replaces the built-in table with a file in the
# same line format.
set -eu

# One `before <UTC instant>` line, then `<tool> <npm package> <exact version>` lines.
BUILTIN_PINS='before 2026-12-04T00:00:00Z
tasks-axi tasks-axi 0.2.6
pi @earendil-works/pi-coding-agent 1.8.0
typescript typescript 7.0.2'

die() {
  printf 'fm-ci-install-tools.sh: %s\n' "$*" >&2
  exit 2
}

[ "$#" -gt 0 ] || die "usage: fm-ci-install-tools.sh <tool>... (tool: tasks-axi, pi, typescript)"

if [ -n "${FM_CI_TOOL_PINS_FILE:-}" ]; then
  pins=$(cat "$FM_CI_TOOL_PINS_FILE") || die "cannot read pin table $FM_CI_TOOL_PINS_FILE"
else
  pins=$BUILTIN_PINS
fi

cutoff=
known=
while read -r tool package version _; do
  [ -n "$tool" ] || continue
  if [ "$tool" = before ]; then
    cutoff=$package
    continue
  fi
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
    die "$tool pins $package@$version, which is not an exact x.y.z release"
  known="$known $tool"
done <<< "$pins"
if ! [[ $cutoff =~ ^[0-9]{4}-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$ ]] ||
  ! ((10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 12 &&
    10#${BASH_REMATCH[2]} >= 1 && 10#${BASH_REMATCH[2]} <= 31 &&
    10#${BASH_REMATCH[3]} <= 23 && 10#${BASH_REMATCH[4]} <= 59 && 10#${BASH_REMATCH[5]} <= 59)); then
  die "the pin table needs one 'before <YYYY-MM-DDTHH:MM:SSZ>' resolution cutoff, got '${cutoff}'"
fi

specs=()
packages=()
for want in "$@"; do
  found=
  while read -r tool package version _; do
    [ "$tool" = "$want" ] && [ "$tool" != before ] || continue
    found=1
    specs+=("$package@$version")
    packages+=("$package")
  done <<< "$pins"
  [ -n "$found" ] || die "unknown tool '$want' (known:$known)"
done

npm install -g "--before=$cutoff" "${specs[@]}"
npm ls -g --depth 0 "${packages[@]}"
