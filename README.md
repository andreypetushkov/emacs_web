# Emacs Web Bridge

A lightweight, disconnect-resilient web frontend for headless GNU Emacs (`emacs --daemon`). Designed for low-bandwidth remote workflows over SSH tunnels where X11 forwarding or pixel streaming (VNC/Xpra) is too heavy or drops state on network disconnects.

Instead of transmitting bitmaps or stateful X11 packets, Emacs serializes its visible window geometry, styled text runs, cursor coordinates, and minibuffer state as compact JSON payloads over a local TCP/WebSocket bridge.

---

## Features

- **Disconnect Survival & Auto-Recovery:** Runs inside a persistent `emacs --daemon` session on Linux. If an SSH tunnel drops or the browser reloads, the client automatically reconnects and sends a `SYNC` request to restore the exact visual state immediately.
- **24-Bit Truecolor Syntax Highlighting:** Resolves Emacs theme faces (e.g., `modus-vivendi`) in pure Elisp—bypassing headless daemon 0-color frame limitations—and transmits compact `[text, fg, bg, bold, italic]` runs.
- **Multi-Window Splits:** Supports arbitrary horizontal and vertical window layouts (`C-x 2`, `C-x 3`, `C-x o`, `C-x 0`, `C-x 1`) with independent per-window scroll positions, points, active/inactive cursors, mode-lines, and vertical scrollbars.
- **Near-Native Keybinding Translation:** Maps physical keyboard events in the browser directly to Emacs `kbd` strings (`C-`, `M-` via `Option`/`Alt`, `s-` via `Cmd`/`Super`, `C-S-<end>`, prefix chords like `C-x`, and `C-g` abort/mark clearing).
- **Dynamic Viewport Sizing & Scrolling:** Measures exact browser character cell dimensions via `ResizeObserver` and syncs rows/columns to Emacs (`RESIZE`), supporting logical line movement (`C-n`/`C-p`), page scrolling (`C-v`/`M-v`), and `C-l` (`recenter-top-bottom` Center → Top → Bottom cycling).
- **Full Mouse & Scrollbar Support:** Click to place point, click-and-drag to highlight Emacs regions, scroll vertically with the mouse wheel/trackpad, or drag/click the custom per-pane vertical scrollbar.
- **Interactive Minibuffer & Completions:** Renders the minibuffer cursor, overlay previews (`icomplete` / `fido` / `vertico`), and an auto-resizing `*Completions*` drawer on `TAB` `TAB`.
- **Bidirectional Clipboard Sync:** Syncs Emacs `kill-ring` operations (`M-w`, `C-w`, `C-k`) to the browser/OS clipboard and supports pasting (`Cmd+V`, `Ctrl+Shift+V`, and `C-y`).

---

## Architecture

```text
+-----------------------+       TCP (127.0.0.1:9999)       +-----------------------+
|  emacs --daemon       | <------------------------------> |  proxy.py             |
|  (emacs-web.el)       |     JSON state / kbd commands    |  (HTTP + WebSockets)  |
+-----------------------+                                  +-----------------------+
                                                                       ^
                                                                       | SSH Tunnel (-L 8080)
                                                                       v
                                                           +-----------------------+
                                                           |  Client Browser       |
                                                           |  (index.html)         |
                                                           +-----------------------+
```

1. **`emacs-web.el` (Linux / WSL):** Runs an embedded TCP server on `127.0.0.1:9999` inside the Emacs daemon. Executes incoming `kbd` commands and control messages (`SYNC`, `RESIZE`, `MOUSE_CLICK`, `MOUSE_DRAG`, `SCROLL`, `PASTE`, `SET_CLIP`), manages undo boundaries and mark deactivation, and serializes visible window runs.
2. **`proxy.py` (Linux / WSL):** Lightweight `asyncio` + `websockets` bridge listening on `127.0.0.1:8080`. Serves `index.html` over HTTP and proxies line-delimited JSON/command frames between the browser WebSocket and Emacs's TCP port.
3. **`index.html` (Client UI):** Single-file HTML/CSS/JS frontend that renders split panes, handles DOM caret hit-testing for mouse events, tracks viewport character dimensions, and translates browser `keydown` events into Emacs key sequences.

---

## Requirements

- **Server (Linux / WSL):**
  - GNU Emacs 28+ (with `json`, `color`, and `cl-lib`)
  - Python 3.8+ with `websockets` (`pip install websockets` or `sudo apt install python3-websockets`)
- **Client (macOS / Windows / Linux):**
  - Chromium-based browser (recommended for `--app=` mode and reliable `e.code` handling) or Safari
  - SSH client (`ssh` or `autossh`)

---

## Quick Start

### 1. Start Emacs Daemon and Proxy on Linux

Place `emacs-web.el`, `proxy.py`, and `index.html` in the same directory, then start the headless Emacs daemon and Python bridge:

```bash
emacs --daemon -l ./emacs-web.el -f emacs-web-start
python3 proxy.py
```

### 2. Forward Port `8080` Over SSH

From your client machine (e.g., macOS):

```bash
ssh -L 8080:127.0.0.1:8080 user@your-linux-host
```

*(Tip: Use `autossh -M 0 -L 8080:127.0.0.1:8080 user@your-linux-host` to automatically rebuild the tunnel after network drops or laptop sleep.)*

### 3. Open the UI in App Mode

Launch a Chromium-based browser in standalone app mode so browser shortcuts (`Cmd+W`, `Cmd+T`, `Cmd+N`) are passed to Emacs instead of closing or opening tabs:

```bash
open -na "Google Chrome" --args --app=http://127.0.0.1:8080
```

*(Replace `"Google Chrome"` with your custom Chromium browser application name, or open `http://127.0.0.1:8080` directly in any browser.)*

---

## Protocol Reference

Communication between the browser and Emacs uses newline-delimited UTF-8 messages:

### Browser → Emacs Commands
- `<kbd-string>` — Any Emacs key sequence (e.g., `C-x`, `C-f`, `M-x`, `C-S-<end>`, `RET`)
- `SYNC` — Request an immediate full screen state render
- `RESIZE <cols> <visRows>` — Update frame dimensions and viewport row count
- `MOUSE_CLICK <winId> <offset>` — Focus window `winId` and move point to `window-start + offset`
- `MOUSE_DRAG <winId> <startOffset> <endOffset>` — Set active region between two character offsets
- `SCROLL <winId> <deltaLines>` — Scroll window `winId` vertically by `deltaLines`
- `PASTE <base64>` — Decode UTF-8 text and insert at point
- `SET_CLIP <base64>` — Sync external clipboard text into `kill-ring` prior to `C-y`

### Emacs → Browser Payloads
- `{"type": "render", "windows": [...], "echo": "...", "mbActive": bool, "mbCursor": int, "completions": "..."}`
- `{"type": "copy", "text": "..."}`

---

## Development Tips

- **Hot-Reloading Elisp Changes:** You can reload `emacs-web.el` into a running daemon without losing open buffers:
  ```bash
  emacsclient -e '(progn (load-file "./emacs-web.el") (emacs-web--send-state))'
  ```
- **Avoid Synchronous Blocking Calls in `emacsclient`:** Never run `(top-level)` directly inside `emacsclient -e` (it unwinds past the server reply handler and hangs `emacsclient`). If needed, schedule it asynchronously via `(run-at-time 0 nil #'top-level)`.
