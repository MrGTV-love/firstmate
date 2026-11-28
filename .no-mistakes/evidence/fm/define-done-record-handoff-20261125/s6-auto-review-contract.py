# Loads the real bin/fm-pr-auto-review.py and asks it for the review contract
# (the text a reader grades against, plus the missing sources that hold the head)
# for tasks in a disposable lab FM_HOME.
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ar", sys.argv[1] + "/bin/fm-pr-auto-review.py")
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
for task in sys.argv[2:]:
    text, absent = ar.contract_text(home, task)
    print(f"=== task {task}")
    print("absent (holds the head, no reader dispatched when nonempty):", absent)
    print("criteria files carried to the reader:", [l for l in text.splitlines() if l.startswith("<!-- ")])
