#!/usr/bin/env bash
# fm-tool.sh - CLI over bin/fm-tools.tsv, the pinned tool registry.
#
# bin/fm-tools-lib.sh owns parsing, the per-version cache, verification, and
# install; its header owns the resolution and trust contract.
#
# Usage:
#   fm-tool.sh version <id>   print the pinned version
#   fm-tool.sh path <id>      print the verified binary's absolute path,
#                             installing it on a miss
#   fm-tool.sh latest         compare every exact pin with its latest upstream
#                             release; exit 0 current, 1 behind, 2 unknown.
#                             Uses only the public release API.
#   fm-tool.sh verify-assets  download every pinned tool's archive for every
#                             platform and check both registry digests; exit 0
#                             when all match, 1 otherwise. Runs nothing it
#                             downloads, and downloads only into a private
#                             directory under the checked tool cache root.
set -eu

# shellcheck source=bin/fm-tools-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-tools-lib.sh"

usage() {
  sed -n '2,/^set -eu$/{/^set -eu$/d;s/^# \{0,1\}//;p;}' "${BASH_SOURCE[0]}"
}

# fm_tool_latest_tag <owner/repo>: the latest release tag without a leading v,
# or return 2.
fm_tool_latest_tag() {
  local repo=$1 json tag
  command -v curl >/dev/null 2>&1 || return 2
  # measured: value=15 date=2026-10-27 host=Mac-Studio.local margin=36x (three public release API reads, slowest 0.414 s)
  json=$(curl -fsSL --max-time 15 -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null) || return 2
  if command -v jq >/dev/null 2>&1; then
    tag=$(printf '%s' "$json" | jq -r '.tag_name // empty' 2>/dev/null)
  else
    tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  fi
  [ -n "$tag" ] || return 2
  printf '%s\n' "${tag#v}"
}

fm_tool_cli_latest() {
  local id ids pinned repo latest behind=0 unknown=0 current=0
  if ! ids=$(fm_tool_ids exact) || [ -z "$ids" ]; then
    fm_tool_err "no exact pins could be read from $(fm_tools_file)"
    return 2
  fi
  for id in $ids; do
    pinned=$(fm_tool_version "$id")
    repo=$(fm_tool_repo "$id")
    if ! latest=$(fm_tool_latest_tag "$repo"); then
      printf '%s: pinned %s, latest UNKNOWN (could not read the %s release API)\n' "$id" "$pinned" "$repo"
      unknown=$((unknown + 1))
    elif [ "$latest" = "$pinned" ]; then
      printf '%s: pinned %s, latest %s (current)\n' "$id" "$pinned" "$latest"
      current=$((current + 1))
    else
      printf '%s: pinned %s, latest %s (BEHIND; bump its tool and asset rows in bin/fm-tools.tsv)\n' \
        "$id" "$pinned" "$latest"
      behind=$((behind + 1))
    fi
  done
  printf 'fm-tool.sh: version check: %s behind, %s unknown, %s current\n' "$behind" "$unknown" "$current" >&2
  [ "$behind" -eq 0 ] || return 1
  [ "$unknown" -eq 0 ] || return 2
  return 0
}

fm_tool_cli_verify_assets() {
  local root work id ids platform verified=0 failed=0
  if ! ids=$(fm_tool_ids) || [ -z "$ids" ]; then
    fm_tool_err "no tools could be read from $(fm_tools_file)"
    return 1
  fi
  # A shared TMPDIR would let another account swap the directory a download
  # lands in, so the work directory sits in the cache root, checked first.
  root=$(fm_tools_dir) || return 1
  fm_tool_private_chain "$root" || {
    fm_tool_err "$root or a directory above it is not owned by you or is writable by others; nothing verified"
    return 1
  }
  work=$(umask 077 && mktemp -d "$root/.verify.XXXXXX") || {
    fm_tool_err "cannot create a work directory in $root"
    return 1
  }
  FM_TOOL_VERIFY_WORK=$work
  trap 'rm -rf "$FM_TOOL_VERIFY_WORK"' EXIT
  for id in $ids; do
    for platform in $(fm_tool_platforms); do
      mkdir "$work/$id-$platform"
      if fm_tool_fetch "$id" "$platform" "$work/$id-$platform" > /dev/null; then
        printf '%s %s %s: archive and executable digests match\n' "$id" "$(fm_tool_version "$id")" "$platform"
        verified=$((verified + 1))
      else
        printf '%s %s %s: FAILED\n' "$id" "$(fm_tool_version "$id")" "$platform"
        failed=$((failed + 1))
      fi
      rm -rf "${work:?}/$id-$platform"
    done
  done
  printf 'fm-tool.sh: asset check: %s verified, %s failed\n' "$verified" "$failed" >&2
  [ "$failed" -eq 0 ]
}

case "${1:-}" in
  version)
    [ "$#" -eq 2 ] || { usage >&2; exit 2; }
    fm_tool_version "$2"
    ;;
  path)
    [ "$#" -eq 2 ] || { usage >&2; exit 2; }
    fm_tool_path "$2"
    ;;
  latest)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    fm_tool_cli_latest
    ;;
  verify-assets)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    fm_tool_cli_verify_assets
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
