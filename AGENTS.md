# AGENTS.md — Autonomous Development Guide for `emacs-web`

You are working inside an isolated WSL/container environment on **emacs-web**, a three-part system that renders a headless `emacs --daemon` session inside a Chromium browser with 24-bit truecolor, multi-window splits, mouse/scrollbar support, `ansi-term`, and bidirectional clipboard sync.

---

## 1. Repository Layout & Architecture

* **`emacs-web.el`** (~550 lines): Emacs Lisp TCP server listening on `127.0.0.1:9999`. Receives newline-delimited key chords (`C-x C-f`, `M-x`, `RET`) and control messages (`RESIZE`, `MOUSE_CLICK`, `MOUSE_DRAG`, `SCROLL`, `PASTE`, `SET_CLIP`, `SYNC`), executes them against the headless frame, and emits JSON `render` and `copy` payloads.
* **`proxy.py`** (~90 lines): Python `asyncio` + `websockets` HTTP/WebSocket bridge listening on `127.0.0.1:8765`. Serves `index.html` over HTTP GET and relays messages between the browser WebSocket and Emacs TCP socket `9999`.
* **`index.html`** (~400 lines): Self-contained vanilla HTML/CSS/JS frontend. Renders `.emacs-pane` splits, mode-lines, custom vertical scrollbars, `#completions`, `#echo`, and translates DOM keyboard/mouse/clipboard events into Emacs protocol commands.
* **`test_e2e.py`** (~160 lines): End-to-end `pytest` + Playwright test suite running real Chromium against a live `emacs --daemon` and `proxy.py`.

---

## 2. Context Window Rules (Strict — Follow Every Turn)

1. **Syntax-check Elisp in < 1 second before running Playwright:**
   ```bash
   emacs -Q --batch -l ./emacs-web.el --eval '(message "Syntax OK")'
   ```
2. **Always run E2E tests after any change:**
   ```bash
   pytest -v test_e2e.py
   ```
   Do not consider a task complete until `pytest -v test_e2e.py` passes with 0 failures.

---

## 3. Critical Headless Emacs Invariants (Do Not Break)

Because `emacs-web--handle-input` runs inside a network process filter rather than Emacs's C interactive command loop, several standard Emacs behaviors require explicit handling in `emacs-web.el`:

1. **Prefix arguments (`emacs-web--prefix-arg`):** Never let `universal-argument` activate `overriding-terminal-local-map` (`universal-argument-map`), which traps subsequent digits `0–9` in `digit-argument`. Manage `C-u` and subsequent digits/`-` via `emacs-web--prefix-arg` and pass it to `(let ((current-prefix-arg emacs-web--prefix-arg)) ...)` before `call-interactively`.
2. **Non-blocking `describe-key` (`C-h k`) & `read-color` (`[Choose]`):** Never call interactive `(read-key-sequence)` or GUI color pickers inside the process filter—they block Emacs's event loop. Keep the `emacs-web--describe-key-pending` state machine and `read-color` / `widget-choose` `completing-read` advices intact.
3. **Per-window `window-point` & `window-start`:** Two split windows viewing the same buffer share one buffer `(point)` but have independent `(window-point win)` and `(window-start win)`. Always capture `saved-pt` *before* `select-window` and restore `(set-window-point win (point))` after commands.
4. **`isearch` (`C-s` / `C-r`):**
   * Preserve `saved-pt` and `isearch-opoint` across `select-window` and rogue `<= 3`-row bottom window deletion so search starts at `point`, not line 1.
   * Exit `isearch` via `(isearch-done)` before non-`isearch-*` commands (leaving `point` at the match), and via `(isearch-done t t)` after restoring `isearch-opoint` on `C-g`.
5. **`ansi-term` (`term-mode`):**
   * Populate `(set--this-command-keys (concat seq))` before `call-interactively` when `seq` consists of characters so `term-send-raw` transmits the actual key instead of stale `RET`.
   * Sync `term-height`, `term-width`, and `set-process-window-size` via `emacs-web--sync-term-sizes`, and anchor the active viewport to `term-home-marker` unless `emacs-web--term-scrolled` is non-nil.
6. **Recursion-free color resolution:** Never call `color-name-to-rgb` inside `color-values` or `color-defined-p` advices (infinite recursion). Use pure-Elisp hex parsing + `assoc` on `color-name-rgb-alist` (`emacs-web--lookup-rgb-16`), and ensure `emacs-web--resolve-face-attrs` handles anonymous face plists (`(:background "...")`) as well as symbols.
7. **Browser viewport layout (`index.html`):**
   * Never call `Element.scrollIntoView()` on `.pane-screen` (it mutates `scrollTop` even with `overflow-y: hidden`). Lock `scrollTop = 0` and adjust `scrollLeft` directly.
   * Keep `user-select: none` on `.pane-screen` so browser text selection does not flash during `MOUSE_DRAG`.

---

## 4. Standard Edit -> Verify -> Commit Workflow

1. **Locate target code:**
   ```bash
   grep -n "emacs-web--" emacs-web.el
   ```
2. **Apply edit** to `emacs-web.el`, `index.html`, or `proxy.py`.
3. **Validate Elisp syntax & loadability:**
   ```bash
   emacs -Q --batch -l ./emacs-web.el --eval '(message "OK")'
   ```
4. **Run automated browser tests:**
   ```bash
   pytest -v test_e2e.py
   ```
5. **Add regression tests:** Whenever you fix a bug or add a feature, add a focused `test_*` function to `test_e2e.py` and verify the full suite passes.
