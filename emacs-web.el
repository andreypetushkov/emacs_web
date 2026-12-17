;;; emacs-web.el --- Minimal headless UI bridge -*- lexical-binding: t; -*-
(require 'json)

(defvar emacs-web--client nil)
(defvar emacs-web--server nil)
(defvar emacs-web--pending-keys nil)

(defun emacs-web--send-state ()
  "Serialize main window and minibuffer/echo area as JSON."
  (when (and emacs-web--client (process-live-p emacs-web--client))
    (condition-case err
        (let* ((main-win (frame-first-window))
               (buf (window-buffer main-win))
               (start (window-start main-win))
               (end (or (window-end main-win t) (with-current-buffer buf (point-max))))
               (pt (window-point main-win))
               (text (with-current-buffer buf
                       (buffer-substring-no-properties start (min end (point-max)))))
               (cursor-offset (max 0 (- pt start)))
               (mb-win (active-minibuffer-window))
               (echo (cond
                      (mb-win
                       (with-current-buffer (window-buffer mb-win)
                         (buffer-substring-no-properties (point-min) (point-max))))
                      (emacs-web--pending-keys
                       (concat (key-description (vconcat emacs-web--pending-keys)) "-"))
                      (t (or (current-message) ""))))
               (mode (format-mode-line mode-line-format nil main-win buf))
               (payload (json-encode
                         `((type . "render")
                           (text . ,text)
                           (cursor . ,cursor-offset)
                           (echo . ,echo)
                           (mbActive . ,(if mb-win t :json-false))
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
         ((or (string= line "C-g") (string= line "C-G"))
          (setq emacs-web--pending-keys nil)
          (message "Quit")
          (run-at-time 0 nil #'emacs-web--send-state)
          (if-let ((mb (active-minibuffer-window)))
              (with-selected-window mb
                (abort-recursive-edit))
            (ignore-errors (keyboard-quit))))
         (t
          (condition-case err
              (with-current-buffer (window-buffer (selected-window))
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
                           (last-input-event ev))
                      (call-interactively binding)
                      (setq last-command binding)))
                   (t
                    (setq emacs-web--pending-keys nil)
                    (message "%s is undefined" (key-description seq))))))
            (error
             (setq emacs-web--pending-keys nil)
             (message "Web key error (%s): %s" line err))))))
    (emacs-web--send-state)))

(defun emacs-web-start (&optional port)
  "Start the Emacs web bridge TCP server on PORT (default 9999)."
  (interactive)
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

(provide 'emacs-web)
