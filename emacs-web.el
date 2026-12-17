;;; emacs-web.el --- Minimal headless UI bridge -*- lexical-binding: t; -*-
(require 'json)

(defvar emacs-web--client nil)
(defvar emacs-web--server nil)

(defun emacs-web--send-state ()
  "Serialize visible window text, cursor, and echo area as JSON."
  (when (and emacs-web--client (process-live-p emacs-web--client))
    (condition-case err
        (let* ((win (selected-window))
               (buf (window-buffer win))
               (start (window-start win))
               (end (or (window-end win t) (with-current-buffer buf (point-max))))
               (pt (window-point win))
               (text (with-current-buffer buf
                       (buffer-substring-no-properties start (min end (point-max)))))
               (cursor-offset (max 0 (- pt start)))
               (echo (or (current-message) ""))
               (mode (format-mode-line mode-line-format nil win buf))
               (payload (json-encode
                         `((type . "render")
                           (text . ,text)
                           (cursor . ,cursor-offset)
                           (echo . ,echo)
                           (mode . ,mode)))))
          (process-send-string emacs-web--client (concat payload "\n")))
      (error
       (message "emacs-web--send-state error: %s" err)))))

(defun emacs-web--handle-input (proc string)
  "Receive Emacs kbd strings separated by newlines and execute them."
  (setq emacs-web--client proc)
  (dolist (line (split-string string "\n" t))
    (cond
     ((string= line "SYNC")
      (emacs-web--send-state))
     (t
      (condition-case err
          (let* ((keys (kbd line))
                 (unread-command-events
                  (append unread-command-events (listify-key-sequence keys))))
            (while unread-command-events
              (let* ((vec (read-key-sequence-vector nil))
                     (ev (aref vec (1- (length vec))))
                     (cmd (key-binding vec)))
                (when cmd
                  (let ((last-command-event ev)
                        (last-input-event ev))
                    (call-interactively cmd)
                    (setq last-command cmd))))))
        (error (message "Web key error (%s): %s" line err))))))
  (emacs-web--send-state))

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
