;;; emacs-web.el --- Headless UI bridge for Emacs over TCP/JSON -*- lexical-binding: t; -*-

(require 'json)
(require 'color)
(require 'cl-lib)
(require 'subr-x)

(defvar emacs-web--client nil)
(defvar emacs-web--server nil)
(defvar emacs-web--debug-log (getenv "EMACS_WEB_DEBUG_LOG")
  "Optional file path for bridge diagnostics.")
(defvar emacs-web--pending-keys nil)
(defvar emacs-web--viewport-rows nil)
(defvar emacs-web--dirty-timer nil)
(defvar emacs-web--face-cache (make-hash-table :test 'equal))
(defvar emacs-web--prefix-arg nil)
(defvar emacs-web--choice-prompt nil)

(defun emacs-web--trace (event &rest details)
  "Append EVENT and DETAILS to `emacs-web--debug-log' when configured."
  (when emacs-web--debug-log
    (condition-case nil
        (write-region
         (format-time-string "%Y-%m-%dT%H:%M:%S%z ") nil
         emacs-web--debug-log t 'silent nil nil)
      (error nil))
    (condition-case nil
        (write-region
         (concat (format "[emacs-web] %s %S\n" event details)) nil
         emacs-web--debug-log t 'silent nil nil)
      (error nil))))

(defun emacs-web--clear-face-cache (&rest _)
  "Invalidate cached face styles after theme changes."
  (clrhash emacs-web--face-cache))

(advice-add 'enable-theme :after #'emacs-web--clear-face-cache)
(advice-add 'disable-theme :after #'emacs-web--clear-face-cache)

(defun emacs-web--read-multiple-choice (orig prompt choices &optional help)
  "Render PROMPT and let the next browser key answer `read-multiple-choice'."
  (let ((emacs-web--choice-prompt
         (concat (substring-no-properties prompt) "  "
                 (mapconcat (lambda (choice)
                              (format "[%c] %s" (car choice) (cadr choice)))
                            choices "  "))))
    (emacs-web--send-state)
    (unwind-protect
        (funcall orig prompt choices help)
      (emacs-web--send-state))))

(advice-add 'read-multiple-choice :around #'emacs-web--read-multiple-choice)

;;; Face & Color Resolution

(defun emacs-web--color-to-hex (color)
  "Convert Emacs COLOR name or hex string to #rrggbb using pure Elisp."
  (when (and (stringp color)
             (not (member color '("unspecified" "unspecified-fg" "unspecified-bg"))))
    (if (string-prefix-p "#" color)
        color
      (when-let ((rgb (color-name-to-rgb color)))
        (format "#%02x%02x%02x"
                (round (* (nth 0 rgb) 255))
                (round (* (nth 1 rgb) 255))
                (round (* (nth 2 rgb) 255)))))))

(defun emacs-web--spec-matches-p (conds)
  "Return non-nil if face spec CONDS matches a truecolor dark graphic display."
  (cond
   ((memq conds '(t default)) t)
   ((not (listp conds)) nil)
   (t
    (cl-every
     (lambda (clause)
       (pcase clause
         (`(type . ,vals) (memq 'graphic vals))
         (`(class . ,vals) (memq 'color vals))
         (`(background . ,vals) (memq 'dark vals))
         (`(min-colors ,n) (<= n 16777216))
         (_ t)))
     conds))))

(defun emacs-web--eval-spec (spec)
  "Evaluate a face SPEC list against a truecolor dark graphic display."
  (when (listp spec)
    (catch 'matched
      (dolist (entry spec)
        (when (and (consp entry) (emacs-web--spec-matches-p (car entry)))
          (throw 'matched (cdr entry))))
      nil)))

(defun emacs-web--resolve-face-attrs (face)
  "Extract truecolor plist from FACE symbol across active themes and defface."
  (let (attrs)
    (dolist (entry (get face 'theme-face))
      (when (or (eq (car entry) 'user)
                (memq (car entry) custom-enabled-themes))
        (when-let ((chosen (emacs-web--eval-spec (cadr entry))))
          (setq attrs (append attrs chosen)))))
    (when-let ((def-spec (get face 'face-defface-spec))
               (def-chosen (emacs-web--eval-spec def-spec)))
      (setq attrs (append attrs def-chosen)))
    (let ((inherit (plist-get attrs :inherit)))
      (if (and inherit (not (eq inherit 'unspecified)))
          (let ((parent (if (listp inherit)
                            (apply #'append (mapcar #'emacs-web--resolve-face-attrs inherit))
                          (emacs-web--resolve-face-attrs inherit))))
            (append attrs parent))
        attrs))))

(defun emacs-web--face-style (face)
  "Resolve FACE (symbol, list, or plist) into a vector [fg bg bold italic]."
  (or (gethash face emacs-web--face-cache)
      (let* ((faces (cond
                     ((null face) nil)
                     ((and (listp face) (keywordp (car face))) (list face))
                     ((listp face) face)
                     (t (list face))))
             fg bg bold italic)
        (dolist (f faces)
          (cond
           ((and (consp f) (eq (car f) 'foreground-color) (stringp (cdr f)))
            (unless fg (setq fg (emacs-web--color-to-hex (cdr f)))))
           ((and (consp f) (eq (car f) 'background-color) (stringp (cdr f)))
            (unless bg (setq bg (emacs-web--color-to-hex (cdr f)))))
           (t
            (let ((attrs (cond
                          ((and (listp f) (keywordp (car f))) f)
                          ((facep f) (emacs-web--resolve-face-attrs f)))))
              (when attrs
                (unless fg
                  (let ((c (plist-get attrs :foreground)))
                    (when (stringp c) (setq fg (emacs-web--color-to-hex c)))))
                (unless bg
                  (let ((c (plist-get attrs :background)))
                    (when (stringp c) (setq bg (emacs-web--color-to-hex c)))))
                (when (memq (plist-get attrs :weight) '(bold extra-bold ultra-bold semi-bold))
                  (setq bold t))
                (when (memq (plist-get attrs :slant) '(italic oblique))
                  (setq italic t)))))))
        (puthash face
                 (vector (or fg "")
                         (or bg "")
                         (if bold 1 0)
                         (if italic 1 0))
                 emacs-web--face-cache))))

(defun emacs-web--extract-runs (start end)
  "Return a vector of [text fg bg bold italic] runs between START and END."
  (when (bound-and-true-p font-lock-mode)
    (ignore-errors (font-lock-ensure start end)))
  (let ((pos start)
        runs)
    (while (< pos end)
      (let* ((next (next-single-property-change pos 'face nil end))
             (face (get-text-property pos 'face))
             (chunk (buffer-substring-no-properties pos next))
             (style (emacs-web--face-style face)))
        (push (vconcat (vector chunk) style) runs)
        (setq pos next)))
    (vconcat (nreverse runs))))

;;; Viewport, Scrolling & Recenter

(defun emacs-web--win-rows (win)
  "Return usable text rows for WIN, scaling browser viewport rows proportionally."
  (let* ((frame (window-frame win))
         (total-body (max 1 (- (frame-height frame) 2)))
         (win-body (max 1 (1- (window-height win)))))
    (if emacs-web--viewport-rows
        (max 1 (round (* emacs-web--viewport-rows (/ (float win-body) total-body))))
      win-body)))

(defvar-local emacs-web--term-scrolled nil
  "Non-nil when user manually scrolled up into `term-mode' scrollback.")

(defun emacs-web--compute-visible-range (win)
  "Compute exact (START . END) buffer positions for WIN."
  (with-current-buffer (window-buffer win)
    (save-excursion
      (let* ((height (emacs-web--win-rows win))
             (pt (window-point win))
             (is-term (and (derived-mode-p 'term-mode)
                           (bound-and-true-p term-home-marker)
                           (marker-position term-home-marker)))
             (start (if (and is-term (not emacs-web--term-scrolled))
                        (marker-position term-home-marker)
                      (window-start win))))
        (goto-char start)
        (setq start (line-beginning-position))
        (when (< pt start)
          (goto-char pt)
          (setq start (line-beginning-position)))
        (let ((vis-lines 0))
          (goto-char start)
          (while (< (point) pt)
            (let ((eol (line-end-position)))
              (if (<= pt eol)
                  (goto-char pt)
                (setq vis-lines (1+ vis-lines))
                (forward-line 1))))
          (when (>= vis-lines height)
            (goto-char pt)
            (forward-line (- (1- height)))
            (setq start (line-beginning-position))))
        (set-window-start win start t)
        (let ((end start)
              (rows-left height))
          (goto-char start)
          (while (and (> rows-left 0) (not (eobp)))
            (setq rows-left (1- rows-left))
            (forward-line 1)
            (setq end (point)))
          (cons start (max end (point))))))))


(defun emacs-web--recenter-advice (orig-fn &optional arg redisplay)
  "Position `window-start' accurately for `recenter' / `recenter-top-bottom' in web mode."
  (if (and emacs-web--client (process-live-p emacs-web--client))
      (let* ((win (selected-window))
             (height (emacs-web--win-rows win))
             (target-row
              (cond
               ((null arg) (/ height 2))
               ((numberp arg) (if (< arg 0) (+ height arg) arg))
               ((consp arg) (/ height 2))
               (t (/ height 2))))
             (target-row (max 0 (min (1- height) target-row))))
        (save-excursion
          (forward-line (- target-row))
          (set-window-start win (line-beginning-position) t)))
    (funcall orig-fn arg redisplay)))

(advice-add 'recenter :around #'emacs-web--recenter-advice)

;;; Minibuffer, Overlays & Window Serialization

(defun emacs-web--buffer-text-with-overlays (buf)
  "Return BUF text from `point-min' to `point-max', including overlay after-strings."
  (with-current-buffer buf
    (let* ((start (point-min))
           (end (point-max))
           (ovs (sort (overlays-in start end)
                      (lambda (a b) (< (overlay-start a) (overlay-start b)))))
           (out "")
           (pos start))
      (dolist (ov ovs)
        (let ((ov-start (max start (overlay-start ov)))
              (after (overlay-get ov 'after-string))
              (disp (overlay-get ov 'display)))
          (when (>= ov-start pos)
            (setq out (concat out (buffer-substring-no-properties pos ov-start)))
            (setq pos ov-start))
          (when (stringp disp)
            (setq out (concat out disp)))
          (when (stringp after)
            (setq out (concat out after)))))
      (concat out (buffer-substring-no-properties pos end)))))

(defun emacs-web--completions-text ()
  "Return text of visible *Completions* window if open, or nil."
  (when-let ((comp-win (get-buffer-window "*Completions*" t)))
    (with-current-buffer (window-buffer comp-win)
      (buffer-substring-no-properties
       (point-min)
       (min (point-max) (+ (point-min) 4000))))))

(defun emacs-web--visible-windows ()
  "Return ordered list of visible user editor windows."
  (cl-remove-if
   (lambda (w)
     (let ((name (buffer-name (window-buffer w))))
       (or (string-prefix-p " " name)
           (window-parameter w 'no-other-window)
           (window-parameter w 'window-side)
           (and (active-minibuffer-window)
                (equal name "*Completions*")))))
   (window-list nil 'nomini)))

(defun emacs-web--serialize-window (win idx active-win reg-bg min-top fh)
  "Serialize a single Emacs window WIN at index IDX into an alist."
  (let* ((buf (window-buffer win))
         (edges (window-edges win))
         (frame (window-frame win))
         (fw (max 1 (frame-width frame)))
         (left (/ (float (nth 0 edges)) fw))
         (top (/ (float (- (nth 1 edges) min-top)) fh))
         (width (/ (float (- (nth 2 edges) (nth 0 edges))) fw))
         (height (/ (float (- (nth 3 edges) (nth 1 edges))) fh))
         (range (emacs-web--compute-visible-range win))
         (start (car range))
         (end (cdr range))
         (pt (window-point win))
         (runs (with-current-buffer buf
                 (emacs-web--extract-runs start end)))
         (cursor-offset (max 0 (- pt start)))
         (is-active (eq win active-win))
         (reg (with-current-buffer buf
                (when (and is-active (use-region-p))
                  (vector (max 0 (- (region-beginning) start))
                          (max 0 (- (region-end) start))))))
         (total-lines (with-current-buffer buf
                        (max 1 (line-number-at-pos (point-max) t))))
         (start-line (with-current-buffer buf
                       (line-number-at-pos start t)))
         (vis-lines (with-current-buffer buf
                      (max 1 (- (line-number-at-pos end t) start-line))))
         (mode (with-current-buffer buf
                 (save-excursion
                   (goto-char pt)
                   (when (and (bound-and-true-p which-function-mode)
                              (boundp 'which-func-table)
                              (fboundp 'which-function))
                     (puthash win (or (which-function) which-func-unknown) which-func-table))
                   (format-mode-line mode-line-format
                                     (if is-active 'mode-line 'mode-line-inactive)
                                     win buf)))))
    `((id . ,idx)
      (active . ,(if is-active t :json-false))
      (left . ,left)
      (top . ,top)
      (width . ,width)
      (height . ,height)
      (runs . ,runs)
      (cursor . ,cursor-offset)
      (region . ,reg)
      (regionBg . ,reg-bg)
      (totalLines . ,total-lines)
      (startLine . ,start-line)
      (visLines . ,vis-lines)
      (mode . ,mode))))

(defun emacs-web--send-state ()
  "Serialize all visible windows and minibuffer/echo area as JSON."
  (when (and emacs-web--client (process-live-p emacs-web--client))
    (emacs-web--trace 'render-start)
    (when emacs-web--dirty-timer
      (cancel-timer emacs-web--dirty-timer)
      (setq emacs-web--dirty-timer nil))
    (condition-case err
        (let* ((saved-msg (current-message))
               (wins (emacs-web--visible-windows))
               (active-win (if (window-minibuffer-p (selected-window))
                               (minibuffer-selected-window)
                             (selected-window)))
               (reg-bg (let ((bg (aref (emacs-web--face-style 'region) 1)))
                         (if (equal bg "") "#5a5a5a" bg)))
               (min-top (if wins
                            (apply #'min (mapcar (lambda (w) (nth 1 (window-edges w))) wins))
                          0))
               (fh (if wins
                       (max 1 (- (apply #'max (mapcar (lambda (w) (nth 3 (window-edges w))) wins)) min-top))
                     1))
               (win-payloads (let ((i 0) res)
                               (dolist (w wins)
                                 (emacs-web--trace 'window-render-start
                                                   (buffer-name (window-buffer w)) i)
                                 (push (emacs-web--serialize-window w i active-win reg-bg min-top fh) res)
                                 (emacs-web--trace 'window-render-done
                                                   (buffer-name (window-buffer w)) i)
                                 (setq i (1+ i)))
                               (vconcat (nreverse res))))
               (mb-win (active-minibuffer-window))
               (mb-cursor (if mb-win
                              (with-current-buffer (window-buffer mb-win)
                                (max 0 (- (window-point mb-win) (point-min))))
                            -1))

               (echo (cond
                      (mb-win
                       (concat
                        (if emacs-web--prefix-arg (format "[C-u %s] " emacs-web--prefix-arg) "")
                        (emacs-web--buffer-text-with-overlays (window-buffer mb-win))))
                      (emacs-web--choice-prompt emacs-web--choice-prompt)
                      (emacs-web--pending-keys
                       (concat (key-description (vconcat emacs-web--pending-keys)) "-"))
                      (emacs-web--prefix-arg
                       (format "C-u %s-" emacs-web--prefix-arg))
                      ((bound-and-true-p isearch-mode)
                       (or saved-msg (concat (isearch-message-prefix) isearch-string)))
                      (t (or saved-msg ""))))
               
               (completions (if mb-win (emacs-web--completions-text) nil))
               (payload (json-encode
                         `((type . "render")
                           (windows . ,win-payloads)
                           (echo . ,echo)
                           (mbActive . ,(if mb-win t :json-false))
                           (mbCursor . ,mb-cursor)
                           (completions . ,completions)))))
          (process-send-string emacs-web--client (concat payload "
"))
          (emacs-web--trace 'render-done))
      (error
       (emacs-web--trace 'render-error err)
       (message "emacs-web--send-state error: %s" err)))))

;;; Clipboard & Async Buffer Updates

(defun emacs-web--copy-to-browser (text)
  "Send copied/killed TEXT from Emacs `kill-ring' to the browser clipboard."
  (when (and (stringp text)
             emacs-web--client
             (process-live-p emacs-web--client))
    (let ((payload (json-encode `((type . "copy") (text . ,text)))))
      (process-send-string emacs-web--client (concat payload "
")))))

(defun emacs-web--schedule-render ()
  "Send UI state at most once per 16ms (~60fps) for async buffer updates."
  (setq emacs-web--dirty-timer nil)
  (emacs-web--send-state))

(defun emacs-web--on-minibuffer-setup ()
  "Render a newly opened minibuffer, including prompts nested in commands."
  (emacs-web--send-state))

(defun emacs-web--on-buffer-change (_beg _end _len)
  "Schedule a debounced render when a visible buffer (e.g., comint) changes."
  (when (and emacs-web--client
             (process-live-p emacs-web--client)
             (not emacs-web--dirty-timer)
             (get-buffer-window (current-buffer) t))
    (setq emacs-web--dirty-timer
          (run-at-time 0.016 nil #'emacs-web--schedule-render))))

(defun emacs-web--sync-term-sizes ()
  "Keep `term-mode' dimensions and PTY window size synced with `emacs-web--win-rows'."
  (dolist (win (emacs-web--visible-windows))
    (with-current-buffer (window-buffer win)
      (when (derived-mode-p 'term-mode)
        (let ((h (emacs-web--win-rows win))
              (w (max 10 (window-body-width win)))
              (proc (get-buffer-process (current-buffer))))
          (setq term-height h
                term-width w)
          (when (and proc (process-live-p proc))
            (set-process-window-size proc h w)))))))

(defun emacs-web--term-output-changed (&rest _)
  "Schedule a browser render after `term-emulate-terminal' updates its buffer."
  (emacs-web--on-buffer-change nil nil nil))

(defun emacs-web--client-sentinel (proc event)
  "Record lifecycle changes for PROC in the optional debug log."
  (emacs-web--trace 'client-status (process-status proc) (string-trim event)))

(with-eval-after-load 'term
  (advice-add 'term-emulate-terminal :after #'emacs-web--term-output-changed))

(defun emacs-web--list-packages-async (orig-fun &rest args)
  "Run `list-packages' with asynchronous archive refresh in the web UI."
  (emacs-web--trace 'list-packages-start package-menu-async args)
  (unwind-protect
      (let ((package-menu-async t))
        (apply orig-fun args))
    (emacs-web--trace 'list-packages-done)))

(defun emacs-web--trace-package-refresh (orig-fun &optional async &rest args)
  "Trace package archive refresh around ORIG-FUN."
  (emacs-web--trace 'package-refresh-start async)
  (unwind-protect
      (apply orig-fun async args)
    (emacs-web--trace 'package-refresh-done)))

(with-eval-after-load 'package
  ;; A synchronous archive refresh blocks the network process filter and
  ;; prevents the bridge from processing later input or sending renders.
  (advice-add 'list-packages :around #'emacs-web--list-packages-async)
  (advice-add 'package-refresh-contents :around #'emacs-web--trace-package-refresh))

;;; Input Handling & Server Lifecycle

(defun emacs-web--handle-input (proc string)
  "Receive Emacs kbd strings and control commands separated by newlines."
  (if (and emacs-web--client
           (process-live-p emacs-web--client)
           (not (eq proc emacs-web--client)))
      ;; This bridge has one shared Emacs frame and one shared prefix state.
      ;; Reject a concurrent connection instead of letting it steal input or renders.
      (delete-process proc)
    (setq emacs-web--client proc)
    (set-process-sentinel proc #'emacs-web--client-sentinel)
    (unwind-protect
        (let* ((input (concat (or (process-get proc 'emacs-web--input-buffer) "")
                            string))
             (parts (split-string input (string 10))))
        ;; TCP delivers a byte stream, not one callback per protocol line.
        ;; Keep the last incomplete command until its newline arrives.
        (process-put proc 'emacs-web--input-buffer (car (last parts)))
        (dolist (line (butlast parts))
          (unless (string-empty-p line)
            (emacs-web--trace
             'input-line
             (cond ((string= line "SYNC") 'sync)
                   ((string-prefix-p "RESIZE " line) 'resize)
                   ((string-prefix-p "MOUSE_" line) 'mouse)
                   ((string-prefix-p "SCROLL " line) 'scroll)
                   ((string-prefix-p "PASTE " line) 'paste)
                   ((string-prefix-p "SET_CLIP " line) 'clipboard)
                   (t 'keyboard)))
            (cond
         ((string= line "SYNC")
          (emacs-web--send-state))
	 ((string-prefix-p "RESIZE " line)
	  (let* ((parts (split-string line " " t))
		 (cols (max 10 (string-to-number (nth 1 parts))))
		 (vis-rows (max 4 (string-to-number (nth 2 parts))))
		 (frame (window-frame (frame-first-window))))
            (setq emacs-web--viewport-rows vis-rows)
            (set-frame-size frame cols (+ vis-rows 2))
            (run-hooks 'window-configuration-change-hook)
            (emacs-web--sync-term-sizes)))
         ((string-prefix-p "MOUSE_CLICK " line)
          (let* ((parts (split-string line " " t))
                 (win-id (string-to-number (nth 1 parts)))
                 (offset (string-to-number (nth 2 parts)))
                 (win (or (nth win-id (emacs-web--visible-windows)) (frame-first-window))))
            (select-window win)
            (with-current-buffer (window-buffer win)
              (deactivate-mark)
              (let ((new-pt (min (point-max) (+ (window-start win) offset))))
                (goto-char new-pt)
                (set-window-point win new-pt)))))
         ((string-prefix-p "MOUSE_DRAG " line)
          (let* ((parts (split-string line " " t))
                 (win-id (string-to-number (nth 1 parts)))
                 (off1 (string-to-number (nth 2 parts)))
                 (off2 (string-to-number (nth 3 parts)))
                 (win (or (nth win-id (emacs-web--visible-windows)) (frame-first-window)))
                 (base (window-start win)))
            (select-window win)
            (with-current-buffer (window-buffer win)
              (set-mark (min (point-max) (+ base off1)))
              (let ((new-pt (min (point-max) (+ base off2))))
                (goto-char new-pt)
                (set-window-point win new-pt))
              (activate-mark))))
         ((string-prefix-p "SCROLL " line)
          (let* ((parts (split-string line " " t))
                 (win-id (string-to-number (nth 1 parts)))
                 (delta (string-to-number (nth 2 parts)))
                 (win (or (nth win-id (emacs-web--visible-windows)) (frame-first-window)))
                 (height (emacs-web--win-rows win)))
            (with-current-buffer (window-buffer win)
              (let* ((total-lines (max 1 (line-number-at-pos (point-max) t)))
                     (cur-start-line (line-number-at-pos (window-start win) t))
                     (max-start-line (max 1 (1+ (- total-lines height))))
                     (target-line (min max-start-line (max 1 (+ cur-start-line delta)))))
                (save-excursion
                  (goto-char (point-min))
                  (forward-line (1- target-line))
                  (set-window-start win (line-beginning-position) t))
		(when (derived-mode-p 'term-mode)
		  (setq emacs-web--term-scrolled (< target-line max-start-line)))
		(let ((new-start (window-start win))
                      (new-end (save-excursion
                                 (goto-char (window-start win))
                                 (forward-line (1- height))
                                 (line-end-position))))
                  (cond
                   ((< (window-point win) new-start) (set-window-point win new-start))
                   ((> (window-point win) new-end) (set-window-point win new-end)))
                  (when (eq win (selected-window))
                    (goto-char (window-point win))))))))
         ((string-prefix-p "PASTE " line)
          (let* ((b64 (substring line 6))
                 (text (decode-coding-string (base64-decode-string b64) 'utf-8))
                 (target-win (or (active-minibuffer-window)
                                 (if (window-minibuffer-p (selected-window))
                                     (frame-first-window)
                                   (selected-window)))))
            (select-window target-win)
            (with-current-buffer (window-buffer target-win)
              (goto-char (window-point target-win))
              (set-window-point target-win (point))
              (when (use-region-p)
                (delete-region (region-beginning) (region-end)))
              (insert text)
              (undo-boundary)
              (let ((interprogram-cut-function nil))
                (kill-new text))
              (unless (window-minibuffer-p target-win)
                (set-window-point target-win (point))))))
         ((string-prefix-p "SET_CLIP " line)
          (let* ((b64 (substring line 9))
                 (text (decode-coding-string (base64-decode-string b64) 'utf-8))
                 (interprogram-cut-function nil))
            (unless (equal text (car kill-ring))
              (kill-new text))))

         (emacs-web--choice-prompt
          (setq unread-command-events
                (append unread-command-events
                        (listify-key-sequence (kbd line)))))

         ((or (string= line "C-g") (string= line "C-G"))
          (setq emacs-web--pending-keys nil
                emacs-web--prefix-arg nil
                prefix-arg nil
                overriding-terminal-local-map nil
                quit-flag nil)
          (message "Quit")
          (run-at-time 0 nil #'emacs-web--send-state)
          (if-let ((mb (active-minibuffer-window)))
              (with-selected-window mb
                (abort-recursive-edit))
            (let ((target-win (if (window-minibuffer-p (selected-window))
                                  (frame-first-window)
                                (selected-window))))
              (select-window target-win)
              (with-current-buffer (window-buffer target-win)
                (if (bound-and-true-p isearch-mode)
                    (progn
                      (when (bound-and-true-p isearch-opoint)
                        (goto-char isearch-opoint)
                        (set-window-point target-win (point)))
                      (isearch-done t t))
                  (deactivate-mark))))))
         ((and (null (active-minibuffer-window))
               (null emacs-web--pending-keys)
               (eq (key-binding (kbd line) t) 'digit-argument)
               (string-match "\\AM-\\([0-9]\\)\\'" line))
          (let ((digit (string-to-number (match-string 1 line))))
            (setq emacs-web--prefix-arg
                  (cond
                   ((numberp emacs-web--prefix-arg)
                    (if (< emacs-web--prefix-arg 0)
                        (- (* (- emacs-web--prefix-arg) 10) digit)
                      (+ (* emacs-web--prefix-arg 10) digit)))
                   ((eq emacs-web--prefix-arg '-) (- digit))
                   (t digit)))))
         
	 ((string= line "C-u")
	  (setq emacs-web--pending-keys nil)
	  (setq emacs-web--prefix-arg
		(cond
		 ((null emacs-web--prefix-arg) '(4))
		 ((consp emacs-web--prefix-arg) (list (* 4 (car emacs-web--prefix-arg))))
		 ((eq emacs-web--prefix-arg '-) '(-4))
		 (t '(4)))))
	 ((and (null (active-minibuffer-window))
	       emacs-web--prefix-arg
               (null emacs-web--pending-keys)
               (member line '("0" "1" "2" "3" "4" "5" "6" "7" "8" "9" "-")))
	  (if (string= line "-")
              (setq emacs-web--prefix-arg
                    (cond ((eq emacs-web--prefix-arg '-) nil)
			  ((numberp emacs-web--prefix-arg) (- emacs-web--prefix-arg))
			  ((consp emacs-web--prefix-arg) (list (- (car emacs-web--prefix-arg))))
			  (t '-)))
            (let ((d (string-to-number line)))
              (setq emacs-web--prefix-arg
                    (cond
                     ((numberp emacs-web--prefix-arg)
                      (if (< emacs-web--prefix-arg 0)
			  (- (* (- emacs-web--prefix-arg) 10) d)
			(+ (* emacs-web--prefix-arg 10) d)))
                     ((eq emacs-web--prefix-arg '-) (- d))
                     (t d))))))
         
         (t
          (condition-case err
              (let ((target-win (or (active-minibuffer-window)
                                    (if (window-minibuffer-p (selected-window))
                                        (frame-first-window)
                                      (selected-window)))))
                (select-window target-win)
                (with-current-buffer (window-buffer target-win)
                  (let* ((events (listify-key-sequence (kbd line)))
                         (seq (vconcat (append emacs-web--pending-keys events)))
                         (binding (key-binding seq t)))
                    (cond
                     ((keymapp binding)
                      (setq emacs-web--pending-keys (append emacs-web--pending-keys events)))

                     ((commandp binding)
                      (setq emacs-web--pending-keys nil)
                      (let* ((ev (aref seq (1- (length seq))))
                             (last-command-event ev)
                             (last-input-event ev)
                             (this-command binding)
                             (real-this-command binding)
                             (current-prefix-arg
                              (unless (active-minibuffer-window)
                                emacs-web--prefix-arg))
                             (saved-pt (window-point target-win)))
                        (setq emacs-web--prefix-arg nil
                              prefix-arg nil)
                        (select-window target-win)
                        (with-current-buffer (window-buffer target-win)
                          (goto-char saved-pt)
                          (set-window-point target-win saved-pt)
                          (when (and (fboundp 'set--this-command-keys)
                                     (cl-every #'characterp seq))
                            (set--this-command-keys (concat seq)))
                          (when (and (bound-and-true-p isearch-mode)
                                     (not (string-prefix-p "isearch-" (symbol-name binding))))
                            (isearch-done))
			  (when (derived-mode-p 'term-mode)
			    (setq emacs-web--term-scrolled nil))
                          (call-interactively binding)
                          (when (active-minibuffer-window)
                            (setq emacs-web--prefix-arg nil))
			  (when (bound-and-true-p isearch-mode)
                            (dolist (w (window-list nil 'nomini))
                              (when (and (> (length (window-list nil 'nomini)) 1)
					 (<= (window-height w) 3))
				(delete-window w))))
                          (run-hooks 'window-configuration-change-hook)
			  (emacs-web--sync-term-sizes)
                          (when (memq binding '(isearch-forward isearch-backward
								isearch-forward-regexp isearch-backward-regexp))
                            (goto-char saved-pt)
                            (set-window-point target-win saved-pt)
                            (setq isearch-opoint saved-pt))
                          (undo-boundary)
                          (when deactivate-mark
                            (deactivate-mark))
                          (let ((cur-win (selected-window)))
                            (unless (window-minibuffer-p cur-win)
                              (set-window-point cur-win (point)))))
                        (setq last-command this-command
                              real-last-command real-this-command)))
                     
                     (t
                      (setq emacs-web--pending-keys nil)
                      (message "%s is undefined" (key-description seq)))))))
            (error
             (setq emacs-web--pending-keys nil
                   emacs-web--prefix-arg nil)
             (message "Web key error (%s): %s" line err))))))))
      (emacs-web--send-state))))

(defun emacs-web-start (&optional port)
  "Start the Emacs web bridge TCP server on PORT (default 9999)."
  (interactive)
  (setq minibuffer-message-timeout 0.05
        line-move-visual nil
        isearch-allow-scroll nil
        isearch-lazy-count nil
        interprogram-cut-function #'emacs-web--copy-to-browser)
  (setq-default truncate-lines t)
  (when (fboundp 'menu-bar-mode) (menu-bar-mode -1))
  (when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
  (when (and emacs-web--client (process-live-p emacs-web--client))
    (delete-process emacs-web--client))
  (setq emacs-web--client nil
        emacs-web--pending-keys nil
        emacs-web--prefix-arg nil)
  (unless custom-enabled-themes
    (load-theme 'modus-vivendi t))
  (clrhash emacs-web--face-cache)
  (when emacs-web--server (delete-process emacs-web--server))
  (setq emacs-web--server
        (make-network-process
         :name "emacs-web-server"
         :server t
         :host 'local
         :service (or port 9999)
         :family 'ipv4
         :filter #'emacs-web--handle-input))
  (add-hook 'post-command-hook #'emacs-web--send-state)
  (add-hook 'minibuffer-setup-hook #'emacs-web--on-minibuffer-setup)
  (add-hook 'after-change-functions #'emacs-web--on-buffer-change)
  (message "emacs-web listening on 127.0.0.1:%d" (or port 9999)))

(provide 'emacs-web)
;;; emacs-web.el ends here
