;;; emacs-web.el --- Headless UI bridge with faces -*- lexical-binding: t; -*-
(require 'json)
(require 'color)
(require 'cl-lib)
(require 'subr-x)

(defvar emacs-web--client nil)
(defvar emacs-web--server nil)
(defvar emacs-web--pending-keys nil)
(defvar emacs-web--viewport-rows nil)


;;(defconst emacs-web--display-attrs
;;  '((type graphic) (class color) (min-colors 16777216) (background dark)))

(defvar emacs-web--face-cache (make-hash-table :test 'equal))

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

(defun emacs-web--compute-visible-range (win)
  "Compute exact (START . END) buffer positions for WIN (1 buffer line = 1 browser row)."
  (with-selected-window win
    (let* ((height (max 1 (or emacs-web--viewport-rows (window-body-height win))))
           (pt (point))
           (start (window-start win)))
      ;; Ensure start is at beginning of a line
      (save-excursion
        (goto-char start)
        (setq start (line-beginning-position)))
      ;; If point moved above window-start, scroll up to point's line
      (when (< pt start)
        (save-excursion
          (goto-char pt)
          (setq start (line-beginning-position))))
      ;; Count buffer lines from start to pt; if >= height, advance start
      (let ((vis-lines 0))
        (save-excursion
          (goto-char start)
          (while (< (point) pt)
            (let ((eol (line-end-position)))
              (if (<= pt eol)
                  (goto-char pt)
                (setq vis-lines (1+ vis-lines))
                (forward-line 1)))))
        (when (>= vis-lines height)
          (save-excursion
            (goto-char pt)
            (forward-line (- (1- height)))
            (setq start (line-beginning-position)))))
      (set-window-start win start t)
      ;; Advance `height` lines from `start` to find `end`
      (let ((end start)
            (rows-left height))
        (save-excursion
          (goto-char start)
          (while (and (> rows-left 0) (not (eobp)))
            (setq rows-left (1- rows-left))
            (forward-line 1)
            (setq end (point))))
        (cons start (max end (point)))))))

(defun emacs-web--send-state ()
  "Serialize main window styled runs, region, and minibuffer/echo area as JSON."
  (when (and emacs-web--client (process-live-p emacs-web--client))
    (condition-case err
        (let* ((main-win (frame-first-window))
               (buf (window-buffer main-win))
               (range (emacs-web--compute-visible-range main-win))
               (start (car range))
               (end (cdr range))
               (pt (window-point main-win))
               (runs (with-current-buffer buf
                       (emacs-web--extract-runs start end)))
               (cursor-offset (max 0 (- pt start)))
               (reg (with-current-buffer buf
                      (when (use-region-p)
                        (vector (max 0 (- (region-beginning) start))
                                (max 0 (- (region-end) start))))))
               (reg-bg (let ((bg (aref (emacs-web--face-style 'region) 1)))
                         (if (equal bg "") "#5a5a5a" bg)))
               (total-lines (with-current-buffer buf
                              (max 1 (line-number-at-pos (point-max) t))))
               (start-line (with-current-buffer buf
                             (line-number-at-pos start t)))
               (vis-lines (with-current-buffer buf
                            (max 1 (- (line-number-at-pos end t) start-line))))
               (mb-win (active-minibuffer-window))
               (mb-cursor (if mb-win
                              (with-current-buffer (window-buffer mb-win)
                                (max 0 (- (window-point mb-win) (point-min))))
                            -1))
               (echo (cond
                      (mb-win
                       (emacs-web--buffer-text-with-overlays (window-buffer mb-win)))
                      (emacs-web--pending-keys
                       (concat (key-description (vconcat emacs-web--pending-keys)) "-"))
                      (t (or (current-message) ""))))
               (completions (if mb-win (emacs-web--completions-text) nil))
               (mode (format-mode-line mode-line-format nil main-win buf))
               (payload (json-encode
                         `((type . "render")
                           (runs . ,runs)
                           (cursor . ,cursor-offset)
                           (region . ,reg)
                           (regionBg . ,reg-bg)
                           (totalLines . ,total-lines)
                           (startLine . ,start-line)
                           (visLines . ,vis-lines)
                           (echo . ,echo)
                           (mbActive . ,(if mb-win t :json-false))
                           (mbCursor . ,mb-cursor)
                           (completions . ,completions)
                           (mode . ,mode)))))
          (process-send-string emacs-web--client (concat payload "\n")))
      (error
       (message "emacs-web--send-state error: %s" err)))))

(defun emacs-web--handle-input (proc string)
  "Receive Emacs kbd strings separated by newlines and execute them."
  (setq emacs-web--client proc)
  (unwind-protect
      (dolist (line (split-string string "\n" t))
        (cond
         ((string= line "SYNC")
          (emacs-web--send-state))
         ((string-prefix-p "RESIZE " line)
          (let* ((parts (split-string line " " t))
             (cols (max 10 (string-to-number (nth 1 parts))))
             (vis-rows (max 4 (string-to-number (nth 2 parts))))
             (frame (window-frame (frame-first-window))))
        (setq emacs-web--viewport-rows vis-rows)
        (set-frame-size frame cols (+ vis-rows 2))))
                 ((string-prefix-p "MOUSE_CLICK " line)
          (let* ((offset (string-to-number (cadr (split-string line " " t))))
                 (main-win (frame-first-window)))
            (with-selected-window main-win
              (deactivate-mark)
              (goto-char (min (point-max) (+ (window-start main-win) offset))))))
         ((string-prefix-p "MOUSE_DRAG " line)
          (let* ((parts (split-string line " " t))
                 (off1 (string-to-number (nth 1 parts)))
                 (off2 (string-to-number (nth 2 parts)))
                 (main-win (frame-first-window))
                 (base (window-start main-win)))
            (with-selected-window main-win
              (set-mark (min (point-max) (+ base off1)))
              (goto-char (min (point-max) (+ base off2)))
              (activate-mark))))
         ((string-prefix-p "SCROLL " line)
       (let* ((delta (string-to-number (cadr (split-string line " " t))))
              (main-win (frame-first-window))
              (height (max 1 (or emacs-web--viewport-rows (window-body-height main-win)))))
         (with-selected-window main-win
           (let* ((total-lines (max 1 (line-number-at-pos (point-max) t)))
                  (cur-start-line (line-number-at-pos (window-start main-win) t))
                  (max-start-line (max 1 (1+ (- total-lines height))))
                  (target-line (min max-start-line (max 1 (+ cur-start-line delta)))))
             (save-excursion
               (goto-char (point-min))
               (forward-line (1- target-line))
               (set-window-start main-win (line-beginning-position) t))
             ;; Keep point inside the newly scrolled viewport
             (let ((new-start (window-start main-win))
                   (new-end (save-excursion
                              (goto-char (window-start main-win))
                              (forward-line (1- height))
                              (line-end-position))))
               (cond
                ((< (point) new-start) (goto-char new-start))
                ((> (point) new-end) (goto-char new-end))))))))
         ((or (string= line "C-g") (string= line "C-G"))
          (setq emacs-web--pending-keys nil)
          (setq quit-flag nil)
          (message "Quit")
          (run-at-time 0 nil #'emacs-web--send-state)
          (if-let ((mb (active-minibuffer-window)))
              (with-selected-window mb
                (abort-recursive-edit))
            (with-selected-window (if (window-minibuffer-p (selected-window))
                                      (frame-first-window)
                                    (selected-window))
              (deactivate-mark))))
         (t
          (condition-case err
              (let ((target-win (or (active-minibuffer-window)
                                    (if (window-minibuffer-p (selected-window))
                                        (frame-first-window)
                                      (selected-window)))))
                (with-selected-window target-win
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
                           (real-this-command binding))
                      (call-interactively binding)
                      (setq last-command this-command
                            real-last-command real-this-command)))
                     (t
                      (setq emacs-web--pending-keys nil)
                      (message "%s is undefined" (key-description seq)))))))
            (error
             (setq emacs-web--pending-keys nil)
             (message "Web key error (%s): %s" line err))))))
    (emacs-web--send-state)))

(defun emacs-web-start (&optional port)
  "Start the Emacs web bridge TCP server on PORT (default 9999)."
  (interactive)
  ;; Load a dark theme suited for daemon mode so faces have rich hex colors
  (unless custom-enabled-themes
    (load-theme 'modus-vivendi t))
  (when emacs-web--server (delete-process emacs-web--server))
  (setq emacs-web--server
        (make-network-process
         :name "emacs-web-server"
         :server t
         :host 'local
         :service (or port 9999)
         :family 'ipv4
         :filter #'emacs-web--handle-input
         :sentinel (lambda (proc _event)
                     (when (process-live-p proc)
                       (setq emacs-web--client proc)
                       (emacs-web--send-state)))))
  (add-hook 'post-command-hook #'emacs-web--send-state)
  (message "emacs-web listening on 127.0.0.1:%d" (or port 9999)))

(defun emacs-web--recenter-advice (orig-fn &optional arg redisplay)
  "Position `window-start' accurately for `recenter' / `recenter-top-bottom' in web mode."
  (if (and emacs-web--client (process-live-p emacs-web--client))
      (let* ((win (selected-window))
             (height (max 1 (or emacs-web--viewport-rows (window-body-height win))))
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

(defun emacs-web--buffer-text-with-overlays (buf)
  "Return BUF text from `point-min' to `point-max', including overlay after-strings."
  (with-current-buffer buf
    (let* ((start (point-min))
           (end (point-max))
           (base (buffer-substring-no-properties start end))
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


(advice-add 'recenter :around #'emacs-web--recenter-advice)

(provide 'emacs-web)
