#!/usr/bin/env python3
"""Lab stand-in for bin/fm-duration.py run: logs the exact runner argv, then runs the wrapped command."""
import os, subprocess, sys
args = sys.argv[1:]
sep = args.index("--")
with open(os.path.join(os.environ["FORGE_DIR"], "duration-calls.log"), "a") as fh:
    fh.write("fm-duration.py " + " ".join(args) + "\n")
sys.exit(subprocess.run(args[sep + 1:]).returncode)
