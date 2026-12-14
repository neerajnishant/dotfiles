;;; lisp/agent-shell/notify.el -*- lexical-binding: t; -*-

;; A desktop notification when an agent-shell session has been waiting on you
;; for `agent-shell-idle-timeout' seconds (30 by default): it finished a turn,
;; it wants permission, or it asked a question. Nothing is sent while the
;; shell is on screen in a focused frame: that frame check is what keeps it
;; quiet while you are already looking at the agent.
;;
;; Where notifications.el has a daemon, clicking the notification shows the
;; shell. On macOS the popup is informational (`osascript` has no action
;; callback); it still carries the same focus suppression.
;;
;; Delivers through Emacs' D-Bus client (notifications.el) where that exists,
;; and through macOS `osascript`/`afplay` on Emacs builds without D-Bus.
;;
;; Tune the wait with `agent-shell-idle-timeout', for example:
;;   (setq agent-shell-idle-timeout '((turn-complete . 10)
;;                                    (permission-request . 1)
;;                                    (elicitation-request . 1)))

(require 'map)
(require 'subr-x)

(defvar-local +agent-shell-notify--id nil
  "Id of this shell's notification on screen, if any.")

(defvar-local +agent-shell-notify--tokens nil
  "This shell's event subscriptions.")

(defvar +agent-shell-notify-sound t
  "Whether a macOS notification also plays a sound.")

(defvar +agent-shell-notify-sound-file "/System/Library/Sounds/Glass.aiff"
  "Sound file played with a macOS notification.")

(defvar +agent-shell-notify-muted-file
  (expand-file-name ".agent-shell-notify-muted"
                    (or (bound-and-true-p doom-user-dir)
                        (expand-file-name "~/.config/doom/")))
  "Create this file to mute agent-shell notifications; delete it to unmute.")

(defvar +agent-shell-notify-muted (file-exists-p +agent-shell-notify-muted-file)
  "When non-nil, no agent-shell notifications are sent.")

(defun +agent-shell-notify--available-p ()
  "Return non-nil if desktop notifications can be sent."
  (if (eq system-type 'darwin)
      (and (executable-find "osascript") t)
    (and (featurep 'dbusbind) (require 'notifications nil t))))

(defun +agent-shell-notify--macos-run (program &rest args)
  "Run PROGRAM with ARGS without waiting; ignore failures."
  (ignore-errors
    (make-process :name "agent-shell-notify"
                  :command (cons program args)
                  :connection-type 'pipe
                  :noquery t
                  :buffer nil)))

(defun +agent-shell-notify--macos-string (text)
  "Escape TEXT for an AppleScript string literal."
  (concat "\""
          (replace-regexp-in-string
           "[\r\n]+" " "
           (replace-regexp-in-string
            "[\"\\\\]" (lambda (match) (concat "\\" match))
            (or text "")))
          "\""))

(defun +agent-shell-notify--macos-send (title body)
  "Show TITLE and BODY as a macOS notification, with an optional sound."
  (when (executable-find "osascript")
    (+agent-shell-notify--macos-run
     "osascript" "-e"
     (format "display notification %s with title %s"
             (+agent-shell-notify--macos-string body)
             (+agent-shell-notify--macos-string title))))
  (when (and +agent-shell-notify-sound
             (file-readable-p +agent-shell-notify-sound-file)
             (executable-find "afplay"))
    (+agent-shell-notify--macos-run "afplay" +agent-shell-notify-sound-file)))

(defun +agent-shell-notify--watching-p (buffer)
  "Return non-nil if BUFFER is on screen in a frame that has focus.
A frame whose focus Emacs can't tell (`unknown') counts as focused."
  (when-let* ((window (get-buffer-window buffer 'visible)))
    (frame-focus-state (window-frame window))))

(defun +agent-shell-notify--body (data)
  "Return what to say for an `idle' event's DATA, or nil to stay quiet."
  (pcase (map-elt data :idle-event)
    ('turn-complete
     (pcase (map-elt data :stop-reason)
       ("cancelled" nil)                ; you stopped it yourself
       ((or "end_turn" 'nil) "Finished")
       (reason (format "Stopped: %s" reason))))
    ('permission-request
     (string-join (delq nil (list "Waiting for permission"
                                  (map-nested-elt data '(:tool-call :title))))
                  ": "))
    ('elicitation-request
     (string-join (delq nil (list "Has a question" (map-elt data :message)))
                  ": "))))

(defun +agent-shell-notify--show (buffer)
  "Bring Emacs forward and show BUFFER."
  (when (buffer-live-p buffer)
    (select-frame-set-input-focus (selected-frame))
    (pop-to-buffer buffer)))

(defun +agent-shell-notify--send (buffer body)
  "Notify about BUFFER with BODY, replacing BUFFER's previous notification."
  (when (and (not +agent-shell-notify-muted)
             (+agent-shell-notify--available-p))
    (with-current-buffer buffer
      (if (eq system-type 'darwin)
          (+agent-shell-notify--macos-send (buffer-name buffer) body)
        (setq +agent-shell-notify--id
              (condition-case nil
                  (notifications-notify
                   :title (buffer-name buffer)
                   :body body
                   :app-name "Emacs"
                   :replaces-id +agent-shell-notify--id
                   :actions '("default" "Show")
                   :on-action (lambda (_id _key) (+agent-shell-notify--show buffer)))
                ;; No notification daemon, or no session bus.
                (dbus-error nil)))))))

(defun +agent-shell-notify--close (buffer)
  "Take down BUFFER's notification, if it has one on screen."
  (with-current-buffer buffer
    (when +agent-shell-notify--id
      (ignore-errors (notifications-close-notification +agent-shell-notify--id))
      (setq +agent-shell-notify--id nil))))

(defun +agent-shell-notify-toggle ()
  "Toggle agent-shell desktop notifications on or off.
The choice persists in `+agent-shell-notify-muted-file`."
  (interactive)
  (setq +agent-shell-notify-muted (not +agent-shell-notify-muted))
  (condition-case err
      (if +agent-shell-notify-muted
          (write-region "" nil +agent-shell-notify-muted-file nil 'silent)
        (when (file-exists-p +agent-shell-notify-muted-file)
          (delete-file +agent-shell-notify-muted-file)))
    (error (message "Agent-shell notifications: %s" err)))
  ;; Take down visible notifications when muting (D-Bus path only).
  (when +agent-shell-notify-muted
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (derived-mode-p 'agent-shell-mode)
          (+agent-shell-notify--close buffer)))))
  (message "Agent-shell notifications %s"
           (if +agent-shell-notify-muted "muted" "on")))

(defun +agent-shell-notify--on-event (buffer event)
  "Handle agent-shell EVENT from BUFFER."
  (pcase (map-elt event :event)
    ('idle
     (unless +agent-shell-notify-muted
       (when-let* ((body (+agent-shell-notify--body (map-elt event :data))))
         (unless (+agent-shell-notify--watching-p buffer)
           (+agent-shell-notify--send buffer body)))))
    ;; You answered the agent, or the shell is going away.
    ((or 'input-submitted 'permission-response 'elicitation-response 'clean-up)
     (+agent-shell-notify--close buffer))))

(defun +agent-shell-notify--subscribe (&optional buffer)
  "Watch BUFFER, the current buffer by default, for times it waits on you."
  (let ((buffer (or buffer (current-buffer))))
    (with-current-buffer buffer
      (unless +agent-shell-notify--tokens
        (setq +agent-shell-notify--tokens
              (mapcar (lambda (event)
                        (agent-shell-subscribe-to
                         :shell-buffer buffer :event event
                         :on-event (lambda (e) (+agent-shell-notify--on-event buffer e))))
                      '(idle input-submitted permission-response
                        elicitation-response clean-up)))))))

;;; Setup

(after! agent-shell
  (add-hook 'agent-shell-mode-hook #'+agent-shell-notify--subscribe)
  ;; Shells already open when this loads.
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'agent-shell-mode)
        (+agent-shell-notify--subscribe buffer)))))
