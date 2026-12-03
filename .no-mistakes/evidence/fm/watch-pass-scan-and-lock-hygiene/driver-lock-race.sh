#!/bin/bash
root=$1 base=$2 gatebin=$3; st=$base/state g=$base/gate; mkdir -p $st $g
export FM_STATE_OVERRIDE=$st
. "$root/bin/fm-wake-lib.sh"
L=$st/.race.lock
FM_GATE_DIR=$g PATH=$gatebin:$PATH /bin/bash -c '. "$1"; fm_lock_try_create "$2" && echo "contender: WON" || echo "contender: refused"' _ "$root/bin/fm-wake-lib.sh" "$L" > $base/contender 2>&1 &
c=$!
i=0; while [ ! -e $g/arrived ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i+1)); done
fm_lock_try_create "$L" || { echo holder failed; exit 1; }
held=$FM_LOCK_OWNER_DIR
: > $g/go; i=0; while [ ! -e $g/linked ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i+1)); done
echo "links nested inside holder's owner dir while contender is mid-acquire: $(find "$held" -type l | wc -l | tr -d ' ')"
fm_lock_release "$L"
: > $g/go2; wait $c; cat $base/contender
echo "after holder release: lock=$([ -e $L -o -L $L ] && echo present || echo gone) owner_dirs_leaked=$(find $st -maxdepth 1 -name '*.owner.*' | wc -l | tr -d ' ')"
ls -A $st | grep owner
