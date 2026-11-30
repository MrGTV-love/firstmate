# Live: fm-duration.py run exports NM_AUTHOR_MODELS from the ship task record
$ FM_DURATION_HOME=$LAB FM_TASK_ID=t1 NM_AUTHOR_MODELS=["grok-4"] fm-duration.py run lab.env -- printenv NM_AUTHOR_MODELS
calibration: "0 of 5 samples for lab.env on <host>"
fallback: "no destructive deadline; collect samples"
["grok-4","claude-opus-4-6","gpt-5.2-codex"]
[exit 0]
$ (no task id) fm-duration.py run lab.env -- printenv NM_AUTHOR_MODELS
calibration: "0 of 5 samples for lab.env on <host>"
fallback: "no destructive deadline; collect samples"
NM_AUTHOR_MODELS=<unset>
[exit 0]
