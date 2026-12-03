. "$1/reenter.sh"; tmux kill-server 2>/dev/null; chmod -R u+w "$FM_HOME"; "$ROOT/bin/fm-lab-home.sh" teardown "$FM_HOME" && rm -rf "$FM_HOME" && echo "removed $FM_HOME"
