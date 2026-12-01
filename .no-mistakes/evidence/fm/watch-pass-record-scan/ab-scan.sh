#!/bin/bash
# A/B driver: source one fm-backend.sh, answer each target, print answer + rc.
lib=$1 state=$2; shift 2
. "$lib"
for t in "$@"; do
  got=$(fm_backend_meta_for_window "$t" "$state" 2>&1; printf ' rc=%s' "$?")
  printf '[%s] -> %s\n' "$t" "${got#"$state"/}"
done
