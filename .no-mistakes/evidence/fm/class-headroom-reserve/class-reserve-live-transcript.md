# Class headroom reserve live transcript

## S1 slack reserve: fresh other waits one page under the edge; higher classes admit; exact edge admits
other (fresh, slack, available=16GiB-1page): fm-cpu-pass: pipeline-start waiting: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none class_reserve=8589934592 priority=other
merge-train same state: admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none priority=merge-train
machinery same state: admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none priority=machinery
vernant-build same state: admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none priority=vernant-build
other after +1 page (projected+S == budget): admitted=True
RESULT: pass

## S2 backward compat: absent file and "0" admit fresh other in the same tight state
absent: other admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none priority=other
config-dir-no-file: other admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none priority=other
zero: other admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none priority=other
RESULT: pass

## S3 GiB reserve "4": idle-host one-start minimum exempt; holds with one active run; admits when 4 GiB is free
idle host, other: admitted=True  fm-cpu-pass: pipeline-start admitted: counted=0 projected=8589934592 budget=11811160064 available=11811160064 held=0 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[none] holding_only=[none] counted_runs=[none] base_need=none base_budget=none class_reserve=4294967296 priority=other
one active run, available=11GiB: fm-cpu-pass: pipeline-start waiting: counted=1 projected=9663676416 budget=12884901888 available=11811160064 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none class_reserve=4294967296 priority=other
available=12GiB (9+4 == 13 == budget): admitted=True
RESULT: pass

## S3b largest 6-digit value "999999" is accepted and holds other even with 40 GiB free
other: fm-cpu-pass: pipeline-start waiting: counted=1 projected=9663676416 budget=44023414784 available=42949672960 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none class_reserve=1073740750258176 priority=other
machinery same state: admitted=True
RESULT: pass

## S4 adversarial: interim base rule (before activation) cannot admit fresh other past the reserve
other: fm-cpu-pass: pipeline-start waiting: counted=2 projected=23622320128 budget=30064771072 available=21474836480 held=8589934592 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[a:step-unknown:7516192768,b:step-unknown:7516192768] holding_only=[none] counted_runs=[a:4294967296,b:4294967296] base_need=18253611008 base_budget=27917287424 class_reserve=8589934592 priority=other
machinery same state: admitted=True
control (no reserve file) other: admitted=True
RESULT: pass

## S5 launch-gate CI-fix resumption is exempt and is served ahead of a reserve-held fresh other
fresh other queued first: fm-cpu-pass: pipeline-start waiting: counted=2 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[ci-resume:ci-waiting:0:unseen] counted_runs=[active-1:1073741824,ci-resume:0] base_need=none base_budget=none class_reserve=8589934592 priority=other
launch-gate (run ci-resume, priority other) queued second: admitted=True; fresh other ran=False
launch-gate decision: fm-cpu-pass: launch-gate admitted: counted=2 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[ci-resume:waiter:0:unseen] counted_runs=[active-1:1073741824,ci-resume:0] base_need=none base_budget=none priority=other
RESULT: pass

## S6 count fallback (cores=6, limit=2): fresh other capped at 1 slot for slack and for a GiB value; machinery uses the reserved slot
reserve=slack other: fm-cpu-pass: pipeline-start waiting: counted=1 limit=1 basis=fallback launched=0 pending=0 starts=1 priority=other class_reserve=1
reserve=slack machinery same state: admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 limit=2 basis=fallback launched=0 pending=0 starts=1 priority=machinery
reserve=4 other: fm-cpu-pass: pipeline-start waiting: counted=1 limit=1 basis=fallback launched=0 pending=0 starts=1 priority=other class_reserve=1
reserve=4 machinery same state: admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 limit=2 basis=fallback launched=0 pending=0 starts=1 priority=machinery
control (no reserve) other: admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 limit=2 basis=fallback launched=0 pending=0 starts=1 priority=other
RESULT: pass

## S6b adversarial: count fallback with limit=1 (cores=3) never reserves the only slot
other, limit=1, idle: admitted=True  fm-cpu-pass: pipeline-start admitted: counted=0 limit=1 basis=fallback launched=0 pending=0 starts=0 priority=other
RESULT: pass

## S7 fail closed: malformed, comment, oversize, unreadable, dangling config waits naming the file (even machinery)
word                 machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value 'bogus' (expected 'slack', '0', or positive GiB);
leading-zero         machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '04' (expected 'slack', '0', or positive GiB);
negative             machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '-2' (expected 'slack', '0', or positive GiB);
plus                 machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '+4' (expected 'slack', '0', or positive GiB);
seven-digits         machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '1000000' (expected 'slack', '0', or positive GiB);
decimal              machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '1.5' (expected 'slack', '0', or positive GiB);
two-lines            machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '2\n3' (expected 'slack', '0', or positive GiB);
comment-then-slack   machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '# reserve one S\nslack' (expected 'slack', '0', or positive GiB);
slack-inline-comment machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value 'slack # one S' (expected 'slack', '0', or positive GiB);
SLACK-upper          machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value 'SLACK' (expected 'slack', '0', or positive GiB);
empty                machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '' (expected 'slack', '0', or positive GiB);
unicode-digit        machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve malformed: invalid value '٤' (expected 'slack', '0', or positive GiB);
dangling-file        machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve unreadable: [Errno 2] No such file or directory: '/private/var/folders/z8/7g01lsx95d77m5k2z1qzsngr0000gn/T/tmp.2f7UVESBcf/admission-8kfynl39/s7-dangling-file/fmhome/config/pipelin
dangling-dir         machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve unreadable: [Errno 2] No such file or directory: '/private/var/folders/z8/7g01lsx95d77m5k2z1qzsngr0000gn/T/tmp.2f7UVESBcf/admission-8kfynl39/s7-dangling-dir/fmhome/config/pipeline
directory            machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve unreadable: [Errno 21] Is a directory: '/private/var/folders/z8/7g01lsx95d77m5k2z1qzsngr0000gn/T/tmp.2f7UVESBcf/admission-8kfynl39/s7-directory/fmhome/config/pipeline-class-reserv
chmod000             machinery held: unknown: class reserve config <case>/fmhome/config/pipeline-class-reserve unreadable: [Errno 13] Permission denied: '/private/var/folders/z8/7g01lsx95d77m5k2z1qzsngr0000gn/T/tmp.2f7UVESBcf/admission-8kfynl39/s7-chmod000/fmhome/config/pipeline-class-rese
RESULT: pass

## S7b accepted forms: surrounding whitespace around slack and around a GiB value still parse
ws-slack: held: fm-cpu-pass: pipeline-start waiting: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none class_reserve=8589934592 priority=other
ws-gib: admitted=True, parsed class_reserve=4294967296 shown=True
RESULT: pass

## S8 fail closed: unresolvable root home (garbage secondmate parent) waits naming the reserve file
machinery held: ...class reserve config <root home>/config/pipeline-class-reserve unreadable: root home unresolved: Command '['bash', '-c', '. "$1" && fm_firstmate_root_home "$2"', 'bash', '/Users/charlesabrooker/.no-mi
RESULT: pass

## S9 secondmate home: reserve is read from the root (parent) home, not the secondmate FM_HOME
reserve only in root home: other held: fm-cpu-pass: pipeline-start waiting: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none class_reserve=8589934592 priority=other
reserve only in secondmate home: other admitted=True  fm-cpu-pass: pipeline-start admitted: counted=1 projected=9663676416 budget=18253594624 available=17179852800 held=1073741824 reservation=3221225472 active_term=1073741824 slack=8589934592 runs_measured=13 readings_measured=1 reserved=[active-1:active:1073741824] holding_only=[none] counted_runs=[active-1:1073741824] base_need=none base_budget=none priority=other
RESULT: pass

## Summary
- pass: S1 slack reserve: fresh other waits one page under the edge; higher classes admit; exact edge admits
- pass: S2 backward compat: absent file and "0" admit fresh other in the same tight state
- pass: S3 GiB reserve "4": idle-host one-start minimum exempt; holds with one active run; admits when 4 GiB is free
- pass: S3b largest 6-digit value "999999" is accepted and holds other even with 40 GiB free
- pass: S4 adversarial: interim base rule (before activation) cannot admit fresh other past the reserve
- pass: S5 launch-gate CI-fix resumption is exempt and is served ahead of a reserve-held fresh other
- pass: S6 count fallback (cores=6, limit=2): fresh other capped at 1 slot for slack and for a GiB value; machinery uses the reserved slot
- pass: S6b adversarial: count fallback with limit=1 (cores=3) never reserves the only slot
- pass: S7 fail closed: malformed, comment, oversize, unreadable, dangling config waits naming the file (even machinery)
- pass: S7b accepted forms: surrounding whitespace around slack and around a GiB value still parse
- pass: S8 fail closed: unresolvable root home (garbage secondmate parent) waits naming the reserve file
- pass: S9 secondmate home: reserve is read from the root (parent) home, not the secondmate FM_HOME
