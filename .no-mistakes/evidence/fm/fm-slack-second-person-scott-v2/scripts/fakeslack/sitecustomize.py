# Disposable fake-Slack fault for a live drive: when FM_TEST_CLOSE_POST_TEXT is set, the product's own replay Slack (bin/fm_slack_replay.Replay)
# answers a chat.postMessage whose text holds that value with SlackError('network_closed'), before anything is stored: a proven non-send.
# Product code is not changed; only the fake Slack misbehaves. Loaded through PYTHONPATH by the real shell entry (python3 bin/fm_slack_watch.py).
import importlib.abc, importlib.machinery, os, sys
class _Hook(importlib.abc.MetaPathFinder):
    def find_spec(self, name, path, target=None):
        if name != 'fm_slack_replay':
            return None
        sys.meta_path.remove(self)
        spec = importlib.machinery.PathFinder.find_spec(name, path)
        real_exec = spec.loader.exec_module
        def exec_module(module):
            real_exec(module)
            needle, real_call = os.environ['FM_TEST_CLOSE_POST_TEXT'], module.Replay.call
            def call(self, method, **fields):
                if method == 'chat.postMessage' and needle in (fields.get('text') or ''):
                    raise module.SlackError('network_closed')
                return real_call(self, method, **fields)
            module.Replay.call = call
        spec.loader.exec_module = exec_module
        return spec
if os.environ.get('FM_TEST_CLOSE_POST_TEXT'):
    sys.meta_path.insert(0, _Hook())
