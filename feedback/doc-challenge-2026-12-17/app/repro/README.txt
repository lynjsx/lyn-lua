Minimal reproductions that would break the app if they lived under ui/ (rename to .lynl to use):
- editor_goto.lynl.txt: `goto continue` / `::continue::` inside a browser handler (DC-12).
- check_syntax_error.lynl.txt: a plain Lua syntax error; `lynlua check` prints a traceback (DC-24).
Tools (../tools): cdp.mjs drives headless Chrome on port 9289 with a JSON plan; two.mjs and clicks.mjs
open isolated browser contexts; restart.sh starts the dev server for this app on a port.
