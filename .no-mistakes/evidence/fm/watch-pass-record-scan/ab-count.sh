#!/bin/bash
# Count subshell entries while every recorded window is looked up once (one watcher pass worth of lookups).
lib=$1 state=$2 n=$3 log=$4
. "$lib"
set -T; _P=0
trap '_d=$BASH_SUBSHELL; [ "$_d" -le "$_P" ] || printf x >> "$log"; _P=$_d' DEBUG
i=0
while [ "$i" -lt "$n" ]; do i=$((i+1)); w=$(printf 'sess:fm-task-%02d' "$i")
  meta=$(fm_backend_meta_for_window "$w" "$state")
done
trap - DEBUG
